defmodule Image.Plug.DerivativeCache.File.Janitor do
  @moduledoc """
  Keeps an `Image.Plug.DerivativeCache.File` directory under its size
  limit.

  Every `:interval` milliseconds the janitor totals the entries in the
  directory. When they exceed `:max_bytes` it deletes entries, least
  recently used first, until they total no more than 90% of the limit,
  so that it is not evicting on every sweep.

  An entry is deleted in two steps, because a web server opens the body
  by name after it has sent the response's headers. The sweep that evicts
  an entry deletes its `.meta` file, after which no request finds it. A
  later sweep deletes the body, once `:interval`, and at least a minute,
  has passed.

  The same rule removes the temporary files, and the bodies without a
  `.meta` file, that renders killed while writing leave behind.

  Start it with `Image.Plug.DerivativeCache.File.child_spec/1`, or let
  the `:image_plug` application start it from
  `config :image_plug, :derivative_cache`.

  """

  use GenServer

  alias Image.Plug.DerivativeCache.File, as: Cache

  # Fraction of `:max_bytes` an over-limit sweep evicts down to.
  @low_watermark 0.9

  # The least time, in seconds, that the body of an evicted entry is kept
  # for the responses that are still reading it.
  @shortest_grace 60

  @doc false
  def child_spec(options) do
    %{
      id: Keyword.fetch!(options, :name),
      start: {__MODULE__, :start_link, [options]},
      type: :worker
    }
  end

  @doc false
  def start_link(options) do
    GenServer.start_link(__MODULE__, options, name: Keyword.fetch!(options, :name))
  end

  @doc """
  Sweeps the directory now and waits for the sweep to finish.

  ### Arguments

  * `janitor` is the janitor's name or pid.

  ### Returns

  * `%{evicted: non_neg_integer(), bytes: non_neg_integer()}` — the
    number of entries evicted and the bytes the remaining entries
    total.

  ### Example

      iex> dir = Path.join(System.tmp_dir!(), "janitor_doc_#{System.unique_integer([:positive])}")
      iex> {:ok, janitor} = Image.Plug.DerivativeCache.File.Janitor.start_link(
      ...>   name: :janitor_doc, dir: dir, max_bytes: 1_000, interval: 60_000)
      iex> Image.Plug.DerivativeCache.File.Janitor.sweep(janitor)
      %{evicted: 0, bytes: 0}

  """
  @spec sweep(GenServer.server()) :: %{evicted: non_neg_integer(), bytes: non_neg_integer()}
  def sweep(janitor) do
    GenServer.call(janitor, :sweep, :infinity)
  end

  @impl GenServer
  def init(options) do
    case Cache.fetch_dir(options) do
      {:ok, dir} ->
        state = %{
          dir: dir,
          max_bytes: Keyword.fetch!(options, :max_bytes),
          interval: Keyword.fetch!(options, :interval)
        }

        schedule(state.interval)
        {:ok, state}

      {:error, error} ->
        {:stop, {:invalid_option, error.message}}
    end
  end

  @impl GenServer
  def handle_call(:sweep, _from, state) do
    {:reply, do_sweep(state), state}
  end

  @impl GenServer
  def handle_info(:sweep, state) do
    _ = do_sweep(state)
    schedule(state.interval)
    {:noreply, state}
  end

  defp schedule(interval) do
    Process.send_after(self(), :sweep, interval)
  end

  defp do_sweep(state) do
    grace = max(div(state.interval, 1_000), @shortest_grace)
    files = list_files(state.dir)
    sizes = Map.new(files, &{&1.path, &1.size})

    remove_leftovers(files, sizes, System.os_time(:second) - grace)

    entries =
      files
      |> Enum.filter(&String.ends_with?(&1.path, ".meta"))
      |> Enum.map(&entry(&1, sizes))

    total =
      entries
      |> Enum.map(& &1.bytes)
      |> Enum.sum()

    if total > state.max_bytes do
      evict(entries, total, trunc(state.max_bytes * @low_watermark))
    else
      %{evicted: 0, bytes: total}
    end
  end

  # Deletes the least recently used entries until the total is at or
  # below `target`.
  defp evict(entries, total, target) do
    entries
    |> Enum.sort_by(& &1.used_at)
    |> Enum.reduce_while(%{evicted: 0, bytes: total}, fn entry, acc ->
      evict_entry(entry, acc, target)
    end)
  end

  defp evict_entry(_entry, %{bytes: bytes} = acc, target) when bytes <= target do
    {:halt, acc}
  end

  # The body's grace period starts now, not when it was written.
  defp evict_entry(entry, acc, _target) do
    _ = Cache.mark_used(entry.body)
    _ = File.rm(entry.meta)
    {:cont, %{evicted: acc.evicted + 1, bytes: acc.bytes - entry.bytes}}
  end

  defp entry(meta_file, sizes) do
    body = String.replace_suffix(meta_file.path, ".meta", "")

    %{
      meta: meta_file.path,
      body: body,
      used_at: meta_file.mtime,
      bytes: meta_file.size + Map.get(sizes, body, 0)
    }
  end

  # Removes the temporary files and the bodies without a `.meta` that are
  # older than `stale_before`: an entry was evicted, or the render that
  # wrote it was killed. A large directory takes a while to list, and an
  # entry may be written again meanwhile, so each is looked at once more.
  defp remove_leftovers(files, sizes, stale_before) do
    for %{path: path, mtime: mtime} <- files,
        mtime < stale_before,
        leftover?(path, &is_map_key(sizes, &1)),
        [%{mtime: mtime}] <- [stat(path)],
        mtime < stale_before,
        leftover?(path, &File.exists?/1) do
      File.rm(path)
    end
  end

  defp leftover?(path, exists?) do
    String.ends_with?(path, ".tmp") or
      (not String.ends_with?(path, ".meta") and not exists?.(path <> ".meta"))
  end

  defp list_files(dir) do
    dir
    |> list_dir()
    |> Enum.map(&Path.join(dir, &1))
    |> Enum.filter(&File.dir?/1)
    |> Enum.flat_map(fn shard ->
      shard
      |> list_dir()
      |> Enum.map(&Path.join(shard, &1))
    end)
    |> Enum.flat_map(&stat/1)
  end

  defp list_dir(dir) do
    case File.ls(dir) do
      {:ok, names} -> names
      {:error, _reason} -> []
    end
  end

  defp stat(path) do
    case File.stat(path, time: :posix) do
      {:ok, %{type: :regular, size: size, mtime: mtime}} ->
        [%{path: path, size: size, mtime: mtime}]

      _other ->
        []
    end
  end
end
