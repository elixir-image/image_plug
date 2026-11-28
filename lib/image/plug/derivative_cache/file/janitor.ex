defmodule Image.Plug.DerivativeCache.File.Janitor do
  @moduledoc """
  Keeps an `Image.Plug.DerivativeCache.File` directory under its size
  limit.

  Every `:interval` milliseconds the janitor totals the entries in the
  directory. When they exceed `:max_bytes` it deletes entries, least
  recently used first, until they total no more than 90% of the limit,
  so that it is not evicting on every sweep. It also removes temporary
  files, and bodies without a `.meta` file, that are older than
  `:interval`: those are left by renders killed while writing.

  Start it with `Image.Plug.DerivativeCache.File.child_spec/1`, or let
  the `:image_plug` application start it from
  `config :image_plug, :derivative_cache`.

  """

  use GenServer

  # Fraction of `:max_bytes` an over-limit sweep evicts down to.
  @low_watermark 0.9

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

  ### Examples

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
    case Image.Plug.DerivativeCache.File.fetch_dir(options) do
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
    now = System.os_time(:second)
    stale_before = now - div(state.interval, 1_000)
    files = list_files(state.dir)

    remove_leftovers(files, stale_before)

    entries =
      files
      |> Enum.filter(&String.ends_with?(&1.path, ".meta"))
      |> Enum.map(&entry(&1, files))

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

  defp evict_entry(entry, acc, _target) do
    _ = File.rm(entry.meta)
    _ = File.rm(entry.body)
    {:cont, %{evicted: acc.evicted + 1, bytes: acc.bytes - entry.bytes}}
  end

  defp entry(meta_file, files) do
    body = String.replace_suffix(meta_file.path, ".meta", "")
    body_size = Enum.find_value(files, 0, fn file -> file.path == body && file.size end)

    %{
      meta: meta_file.path,
      body: body,
      used_at: meta_file.mtime,
      bytes: meta_file.size + body_size
    }
  end

  # Temporary files, and bodies whose `.meta` was never written, older
  # than one interval belong to renders that were killed mid-write.
  defp remove_leftovers(files, stale_before) do
    metas = MapSet.new(files, & &1.path)

    for file <- files, file.mtime < stale_before, leftover?(file.path, metas) do
      File.rm(file.path)
    end
  end

  defp leftover?(path, metas) do
    String.ends_with?(path, ".tmp") or
      (not String.ends_with?(path, ".meta") and not MapSet.member?(metas, path <> ".meta"))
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
