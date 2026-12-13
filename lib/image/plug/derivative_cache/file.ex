defmodule Image.Plug.DerivativeCache.File do
  @moduledoc """
  On-disk `Image.Plug.DerivativeCache`.

  Each entry is two files in a directory named after the key's first
  two characters: the body, and a small `.meta` file holding the
  content type and response headers. Both are written to temporary
  files and renamed into place, the `.meta` file last, so a reader
  sees either a complete entry or none. A hit updates the `.meta`
  file's modification time, which is what eviction orders by.

  ### Configuration

  Options may be given with the module, per mount, or in the
  application environment, which supplies any option the mount does
  not:

      # config/runtime.exs
      config :image_plug, :derivative_cache,
        dir: "/var/cache/image_plug",
        max_bytes: 2_000_000_000

      # endpoint
      plug Image.Plug, ..., derivative_cache: Image.Plug.DerivativeCache.File

  * `:dir` (required) — absolute path of the cache directory. It is
    created when needed.

  * `:max_bytes` — the size, in bytes, the janitor keeps the directory
    under. Defaults to `1_073_741_824` (1 GiB).

  * `:interval` — milliseconds between janitor sweeps. Defaults to
    `60_000`.

  ### Eviction and supervision

  Writes never check the size limit; a janitor process sweeps the
  directory every `:interval`. When the entries total more than
  `:max_bytes` it deletes the least recently used until they total no
  more than 90% of it, and it removes temporary files left by renders
  that were killed mid-write. Without a janitor the directory grows
  without bound.

  The body of a deleted entry stays on disk for one more `:interval`,
  and for at least a minute, because a response may still be reading it.
  The directory can hold that much more than `:max_bytes`. To empty a
  cache that is in use, delete the `.meta` files and leave the bodies to
  the janitor.

  When `config :image_plug, :derivative_cache` names a `:dir`, the
  `:image_plug` application starts the janitor for it. A host that
  sets the dependency to `runtime: false`, or that runs more than one
  cache directory, starts a janitor per directory itself:

      children = [
        {Image.Plug.DerivativeCache.File, dir: "/var/cache/image_plug", max_bytes: 2_000_000_000},
        MyAppWeb.Endpoint
      ]

  """

  @behaviour Image.Plug.DerivativeCache

  require Record

  alias Image.Plug.Error

  Record.defrecordp(
    :file_info,
    Record.extract(:file_info, from_lib: "kernel/include/file.hrl")
  )

  @default_max_bytes 1_073_741_824
  @default_interval 60_000

  @key_pattern ~r/\A[A-Za-z0-9_-]{2,}\z/

  @doc """
  Returns a child specification for the janitor that keeps a cache
  directory under its size limit.

  ### Arguments

  * `options` is a keyword list. Options not given are taken from
    `config :image_plug, :derivative_cache`.

  ### Options

  * `:dir` (required) — the cache directory.

  * `:max_bytes` — the size limit. Defaults to `1_073_741_824`.

  * `:interval` — milliseconds between sweeps. Defaults to `60_000`.

  * `:name` — the janitor's name. Defaults to
    `Image.Plug.DerivativeCache.File.Janitor`.

  ### Returns

  * A `t:Supervisor.child_spec/0`.

  ### Example

      iex> spec = Image.Plug.DerivativeCache.File.child_spec(dir: "/tmp/cache", name: :my_janitor)
      iex> spec.id
      :my_janitor

  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(options \\ []) do
    options = with_defaults(options)

    options
    |> Keyword.put_new(:name, __MODULE__.Janitor)
    |> __MODULE__.Janitor.child_spec()
  end

  @impl Image.Plug.DerivativeCache
  def get(key, options) do
    options = with_defaults(options)

    with {:ok, dir} <- fetch_dir(options),
         :ok <- validate_key(key),
         {:ok, meta} <- read_meta(meta_path(dir, key)),
         {:ok, entry} <- parse_meta(meta),
         {:ok, body_path} <- existing(body_path(dir, key)) do
      _ = mark_used(meta_path(dir, key))
      {:ok, {:file, body_path}, entry}
    end
  end

  @impl Image.Plug.DerivativeCache
  def put(key, body, entry, options) do
    options = with_defaults(options)

    with {:ok, dir} <- fetch_dir(options),
         :ok <- validate_key(key),
         :ok <- File.mkdir_p(shard_dir(dir, key)),
         :ok <- write_atomically(body_path(dir, key), body) do
      write_atomically(meta_path(dir, key), encode_meta(entry))
    end
  end

  @doc false
  def with_defaults(options) do
    configured = Application.get_env(:image_plug, :derivative_cache, [])

    [max_bytes: @default_max_bytes, interval: @default_interval]
    |> Keyword.merge(configured)
    |> Keyword.merge(options)
  end

  @doc false
  def fetch_dir(options) do
    case Keyword.get(options, :dir) do
      dir when is_binary(dir) and dir != "" ->
        validate_dir(dir)

      other ->
        {:error,
         Error.new(:invalid_option, "Image.Plug.DerivativeCache.File needs a :dir",
           details: %{dir: other}
         )}
    end
  end

  defp validate_dir(dir) do
    if Path.type(dir) == :absolute do
      {:ok, Path.expand(dir)}
    else
      {:error,
       Error.new(:invalid_option, "Image.Plug.DerivativeCache.File :dir must be absolute",
         details: %{dir: dir}
       )}
    end
  end

  defp validate_key(key) when is_binary(key) do
    if Regex.match?(@key_pattern, key) do
      :ok
    else
      {:error, :invalid_key}
    end
  end

  defp validate_key(_key) do
    {:error, :invalid_key}
  end

  defp read_meta(path) do
    case File.read(path) do
      {:ok, meta} -> {:ok, meta}
      {:error, :enoent} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  defp existing(path) do
    if File.regular?(path) do
      {:ok, path}
    else
      {:error, :not_found}
    end
  end

  # The `.meta` file is the content type on the first line, then one
  # `name: value` header per line.
  defp encode_meta(%{content_type: content_type, headers: headers}) do
    lines = [content_type | Enum.map(headers, fn {name, value} -> "#{name}: #{value}" end)]
    Enum.join(lines, "\n")
  end

  defp parse_meta(meta) do
    case String.split(meta, "\n") do
      [content_type | header_lines] when content_type != "" ->
        {:ok,
         %{content_type: content_type, headers: Enum.flat_map(header_lines, &parse_header/1)}}

      _other ->
        {:error, :not_found}
    end
  end

  defp parse_header(line) do
    case String.split(line, ": ", parts: 2) do
      [name, value] -> [{name, value}]
      _other -> []
    end
  end

  defp write_atomically(path, contents) do
    temporary = "#{path}.#{System.unique_integer([:positive])}.tmp"

    with :ok <- File.write(temporary, contents) do
      rename(temporary, path)
    end
  end

  defp rename(temporary, path) do
    case File.rename(temporary, path) do
      :ok ->
        :ok

      {:error, _reason} = error ->
        _ = File.rm(temporary)
        error
    end
  end

  # Sets a file's modification time to now. `File.touch/1` would create a
  # file that the janitor has just deleted.
  @doc false
  @spec mark_used(Path.t()) :: :ok | {:error, File.posix()}
  def mark_used(path) do
    now = System.os_time(:second)
    :file.write_file_info(path, file_info(mtime: now), [:raw, time: :posix])
  end

  @doc false
  def shard_dir(dir, key) do
    Path.join(dir, binary_part(key, 0, 2))
  end

  @doc false
  def body_path(dir, key) do
    Path.join(shard_dir(dir, key), key)
  end

  @doc false
  def meta_path(dir, key) do
    body_path(dir, key) <> ".meta"
  end
end
