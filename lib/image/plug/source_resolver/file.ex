defmodule Image.Plug.SourceResolver.File do
  @moduledoc """
  Source resolver that reads images from a configured root directory.

  Maps `%Image.Plug.Source{kind: :path, ref: "/foo/bar.jpg"}` onto
  `<root>/foo/bar.jpg`. A `:hosted` source is served the same way,
  with its image id as the path: the Cloudflare hosted form
  `/<account>/site/media/a.jpg/thumbnail` reads `<root>/site/media/a.jpg`
  and applies the `thumbnail` variant. `:url` sources are refused.

  Decoding is streaming-friendly: the file path is passed straight to
  `Image.open/2`, which lets libvips mmap or progressively decode
  rather than slurping the file into a binary first.

  ### Configuration

  * `:root` (required) — absolute path to the directory under which
    source files live.

  * `:allowed_paths` — the paths under `:root` that may be served, as
    a list of globs or `Regex`es matched against the path relative to
    the root (without a leading `/`), or `:any`. In a glob, `*`
    matches within one path segment, `**` across segments, `**/` any
    number of whole directories and `?` one character. Defaults to
    `:any`. Set it whenever the root holds files that are not meant to
    be public, such as visitor form uploads: for example
    `allowed_paths: ["*/media/**"]` serves `site/media/a.jpg` and
    `site/media/2026/b.jpg` but not `site/forms/cv.pdf`. A path that
    does not match is refused with `:source_not_allowed` (403) before
    the file is touched, so the response does not reveal whether the
    file exists.

  * `:allowed_formats` — the source formats that will be decoded, as a
    list of `t:Image.Plug.SourceFormat.format/0` atoms, or `:any`.
    Defaults to `Image.Plug.SourceFormat.default_formats/0`: JPEG, PNG,
    WebP, AVIF, HEIF and GIF. The format is identified from the file's
    bytes, not its extension, before libvips opens it, and checked
    again against the loader libvips used. A source in any other
    format, including SVG and PDF, is refused with
    `:unsupported_source_format` (415).

  * `:fail_on` — how damaged a source may be before it is refused, as
    for `Image.open/2`: `:none`, `:truncated`, `:error` or `:warning`.
    Defaults to `:truncated`, which refuses a JPEG, PNG or GIF that is
    cut short with `:unsupported_source_format` (415). With `:none`,
    such an image is served, and cached, with whatever is missing left
    blank. That includes a JPEG or GIF that lacks only its end marker and so
    looks whole: set `:none` if the root holds many of those.

  * `:pages` — `1` to open the first frame of an animated GIF or WebP, or
    `:all` to open every frame. `Image.Plug` sets it for each request,
    to `:all` when the response may be an animation. Defaults to `1`.

  * `:shrink` — a function of the header image that returns the factor
    the request reduces the image by, as for `Image.open/2`, which then
    opens a JPEG or WebP at a fraction of its size. `Image.Plug` sets it
    for a request that scales the whole image down (see
    `Image.Plug.Pipeline.ShrinkOnLoad`). Omit it to open the whole image.

  ### Security

  Path traversal is blocked at three levels: `Image.Plug.Source.path/1`
  rejects `..` segments before the source reaches the resolver, the
  resolver checks that the expanded path is inside the root, and it
  then resolves every symlink in the path and refuses one whose real
  location is outside the real root (`:source_not_allowed`). The file
  that is opened is the resolved one, and `:allowed_paths` is matched
  against its resolved location, so a symlink cannot lead from an
  allowed directory into a disallowed one.

  """

  @behaviour Image.Plug.SourceResolver

  alias Image.Plug.{Error, Source, SourceFormat}

  # A path that resolves through more symlinks than this is refused,
  # as the kernel refuses it with ELOOP.
  @max_symlinks 40

  # Bytes read to identify the source format before libvips opens it.
  @sniff_bytes 4096

  @impl Image.Plug.SourceResolver
  def load(%Source{kind: :path, ref: ref} = _source, options) when is_binary(ref) do
    allowed_formats = Keyword.get(options, :allowed_formats, SourceFormat.default_formats())

    with {:ok, absolute_path, %{mtime: mtime, size: size}} <- locate(ref, options),
         {:ok, fail_on} <- SourceFormat.fail_on(options),
         {:ok, image} <- open(absolute_path, fail_on, open_options(options)),
         {:ok, format} <- SourceFormat.loaded(image),
         :ok <- SourceFormat.ensure_allowed(format, allowed_formats) do
      meta = %{
        content_type: SourceFormat.content_type(format),
        etag_seed: seed(absolute_path, size, mtime),
        last_modified: mtime_to_datetime(mtime),
        byte_size: size
      }

      {:ok, image, meta}
    end
  end

  # A hosted image id names a file under the root, so the hosted
  # delivery form (`/<account>/<image-id>/<variant>`) can serve the
  # same files as the path form, under the same checks.
  def load(%Source{kind: :hosted, ref: {_account, image_id}} = _source, options)
      when is_binary(image_id) do
    with {:ok, source} <- Source.path("/" <> image_id) do
      load(source, options)
    end
  end

  def load(%Source{kind: kind} = _source, _options) do
    unsupported_kind(kind)
  end

  @impl Image.Plug.SourceResolver
  def etag_seed(%Source{kind: :path, ref: ref} = _source, options) when is_binary(ref) do
    with {:ok, absolute_path, %{mtime: mtime, size: size}} <- locate(ref, options) do
      {:ok, seed(absolute_path, size, mtime)}
    end
  end

  def etag_seed(%Source{kind: :hosted, ref: {_account, image_id}} = _source, options)
      when is_binary(image_id) do
    with {:ok, source} <- Source.path("/" <> image_id) do
      etag_seed(source, options)
    end
  end

  def etag_seed(%Source{kind: kind} = _source, _options) do
    unsupported_kind(kind)
  end

  # The checks `load/2` and `etag_seed/2` share: the path resolves under
  # the root, is allowed, is a regular file, and sniffs as an allowed
  # format. Reads no more than `@sniff_bytes` and never opens libvips.
  defp locate(ref, options) do
    allowed_paths = Keyword.get(options, :allowed_paths, :any)
    allowed_formats = Keyword.get(options, :allowed_formats, SourceFormat.default_formats())

    with {:ok, root} <- fetch_root(options),
         {:ok, candidate} <- resolve(root, ref),
         {:ok, absolute_path} <- real_path_within(root, candidate),
         :ok <- ensure_path_allowed(root, absolute_path, allowed_paths),
         {:ok, %{type: file_type} = stat} <- file_stat(absolute_path),
         :ok <- ensure_regular(file_type, absolute_path),
         {:ok, sniffed} <- sniff(absolute_path),
         :ok <- SourceFormat.ensure_allowed(sniffed, allowed_formats) do
      {:ok, absolute_path, stat}
    end
  end

  defp seed(absolute_path, size, mtime) do
    IO.iodata_to_binary([
      absolute_path,
      "|",
      Integer.to_string(size),
      "|",
      Integer.to_string(mtime_to_unix(mtime))
    ])
  end

  defp unsupported_kind(kind) do
    {:error,
     Error.new(:invalid_option, "SourceResolver.File only handles :path and :hosted sources",
       details: %{got_kind: kind}
     )}
  end

  defp fetch_root(options) do
    case Keyword.fetch(options, :root) do
      {:ok, root} when is_binary(root) ->
        if Path.type(root) == :absolute do
          root
          |> Path.expand()
          |> real_path()
        else
          {:error,
           Error.new(:invalid_option, "SourceResolver.File :root must be an absolute path",
             details: %{root: root}
           )}
        end

      _ ->
        {:error, Error.new(:invalid_option, "SourceResolver.File requires a :root option")}
    end
  end

  defp resolve(root, "/" <> rest) do
    candidate = Path.expand(rest, root)

    if String.starts_with?(candidate, root <> "/") or candidate == root do
      {:ok, candidate}
    else
      {:error,
       Error.new(:invalid_option, "resolved source path escapes the configured root",
         details: %{path: rest}
       )}
    end
  end

  defp resolve(_root, ref) do
    {:error, Error.new(:invalid_option, "source path must be absolute", details: %{path: ref})}
  end

  # Resolves every symlink in `candidate` and refuses the result unless
  # it is still inside the (already real) root. The returned path has
  # no symlinks left, so the file opened is the file that was checked.
  defp real_path_within(root, candidate) do
    with {:ok, real} <- real_path(candidate) do
      if inside?(root, real) do
        {:ok, real}
      else
        {:error,
         Error.new(:source_not_allowed, "source path resolves outside the configured root",
           details: %{path: Path.relative_to(candidate, root)}
         )}
      end
    end
  end

  defp inside?(root, path) do
    path == root or String.starts_with?(path, String.trim_trailing(root, "/") <> "/")
  end

  defp real_path(path) do
    path
    |> Path.split()
    |> resolve_links("/", 0)
  end

  defp resolve_links(_components, _resolved, count) when count > @max_symlinks do
    {:error, Error.new(:source_not_allowed, "source path resolves through too many symlinks")}
  end

  defp resolve_links([], resolved, _count) do
    {:ok, resolved}
  end

  defp resolve_links(["/" | rest], _resolved, count) do
    resolve_links(rest, "/", count)
  end

  defp resolve_links([component | rest], resolved, count) do
    candidate = Path.join(resolved, component)

    case :file.read_link_all(candidate) do
      {:ok, target} ->
        target
        |> IO.chardata_to_string()
        |> Path.expand(resolved)
        |> Path.split()
        |> Kernel.++(rest)
        |> resolve_links("/", count + 1)

      {:error, _not_a_link} ->
        resolve_links(rest, candidate, count)
    end
  end

  defp ensure_path_allowed(_root, _absolute_path, :any) do
    :ok
  end

  defp ensure_path_allowed(root, absolute_path, [_ | _] = patterns) do
    relative = Path.relative_to(absolute_path, root)

    if Enum.any?(patterns, &path_matches?(&1, relative)) do
      :ok
    else
      {:error,
       Error.new(:source_not_allowed, "source path is not on the allow-list",
         details: %{path: relative}
       )}
    end
  end

  defp ensure_path_allowed(_root, _absolute_path, other) do
    {:error,
     Error.new(
       :invalid_option,
       "SourceResolver.File :allowed_paths must be :any or a non-empty list of globs or regexes",
       details: %{allowed_paths: other}
     )}
  end

  defp path_matches?(%Regex{} = regex, relative) do
    Regex.match?(regex, relative)
  end

  defp path_matches?(glob, relative) when is_binary(glob) do
    glob
    |> glob_to_regex()
    |> Regex.match?(relative)
  end

  defp path_matches?(_other, _relative) do
    false
  end

  # `**/` matches any number of whole directories (including none),
  # `**` anything, `*` anything within one segment and `?` one
  # character within a segment. Everything else is literal.
  defp glob_to_regex(glob) do
    source =
      glob
      |> String.trim_leading("/")
      |> glob_tokens([])
      |> IO.iodata_to_binary()

    Regex.compile!("\\A" <> source <> "\\z")
  end

  defp glob_tokens("", acc) do
    Enum.reverse(acc)
  end

  defp glob_tokens("**/" <> rest, acc) do
    glob_tokens(rest, ["(?:[^/]*/)*" | acc])
  end

  defp glob_tokens("**" <> rest, acc) do
    glob_tokens(rest, [".*" | acc])
  end

  defp glob_tokens("*" <> rest, acc) do
    glob_tokens(rest, ["[^/]*" | acc])
  end

  defp glob_tokens("?" <> rest, acc) do
    glob_tokens(rest, ["[^/]" | acc])
  end

  defp glob_tokens(<<char::utf8, rest::binary>>, acc) do
    glob_tokens(rest, [Regex.escape(<<char::utf8>>) | acc])
  end

  # Reads the start of the file so its format can be checked before
  # libvips opens it; libvips parses SVG and PDF documents as soon as
  # it reads their header.
  defp sniff(absolute_path) do
    case File.open(absolute_path, [:read, :binary], &IO.binread(&1, @sniff_bytes)) do
      {:ok, head} when is_binary(head) ->
        SourceFormat.sniff(head)

      _empty_or_error ->
        {:error,
         Error.new(:unsupported_source_format, "could not read source file",
           details: %{path: absolute_path}
         )}
    end
  end

  defp file_stat(absolute_path) do
    case File.stat(absolute_path, time: :posix) do
      {:ok, stat} ->
        {:ok, %{type: stat.type, mtime: stat.mtime, size: stat.size}}

      {:error, :enoent} ->
        {:error,
         Error.new(:source_not_found, "source file does not exist",
           details: %{path: absolute_path}
         )}

      {:error, reason} ->
        {:error,
         Error.new(:source_fetch_error, "could not stat source file",
           details: %{path: absolute_path, reason: reason}
         )}
    end
  end

  defp ensure_regular(:regular, _absolute_path) do
    :ok
  end

  defp ensure_regular(other, absolute_path) do
    {:error,
     Error.new(:invalid_option, "source path is not a regular file",
       details: %{path: absolute_path, type: other}
     )}
  end

  # Mirrors the canonical streaming pipeline shape used in the
  # `Image` library's own test suite (`stream_image_test.exs`):
  #
  #     path
  #     |> File.stream!(2048, [])
  #     |> Image.open()
  #     |> ...transforms...
  #     |> Image.stream!(suffix: ".jpg")
  #     |> Enum.reduce_while(conn, &Plug.Conn.chunk(&2, &1))
  #
  # The 2048-byte chunk size matches Image's documented examples;
  # libvips reads from the enum on demand, so memory use stays
  # bounded regardless of source size.
  defp open(absolute_path, fail_on, open_options) do
    stream = File.stream!(absolute_path, 2048, [])

    case Image.open(stream, [fail_on: fail_on] ++ open_options) do
      {:ok, image} ->
        {:ok, image}

      {:error, reason} ->
        {:error,
         Error.new(:unsupported_source_format, "could not decode source image",
           details: %{path: absolute_path, reason: format_reason(reason)}
         )}
    end
  end

  # The options of a request that `Image.open/2` takes as they are.
  defp open_options(options) do
    [pages: Keyword.get(options, :pages, 1)] ++ Keyword.take(options, [:shrink])
  end

  defp mtime_to_unix(unix) when is_integer(unix) do
    unix
  end

  defp mtime_to_datetime(unix) when is_integer(unix) do
    case DateTime.from_unix(unix) do
      {:ok, datetime} -> datetime
      _ -> nil
    end
  end

  # Image.open/2 returns `{:error, %Image.Error{message: binary}}`.
  defp format_reason(%{message: message}) when is_binary(message) do
    message
  end
end
