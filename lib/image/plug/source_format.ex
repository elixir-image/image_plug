defmodule Image.Plug.SourceFormat do
  @moduledoc """
  Identifies the format of a source image and checks it against an
  allow-list.

  libvips picks a loader by sniffing the bytes, not by file extension,
  so a file named `photo.jpg` that holds an SVG or a PDF is decoded as
  one. Source resolvers use this module to refuse any format the host
  has not allowed, by content rather than by name.

  `sniff/1` identifies a format from the first bytes of a source,
  before libvips opens it. `loaded/1` identifies it from the loader
  libvips used, after the header is read but before any pixels are
  decoded. `ensure_allowed/2` checks a format against an allow-list.

  ### Formats

  The default allow-list, `default_formats/0`, is the raster formats
  browsers and phones produce: `:jpeg`, `:png`, `:webp`, `:avif`,
  `:heif` and `:gif`. The other formats a resolver may name are
  `:tiff`, `:jxl`, `:jp2k`, `:svg`, `:pdf` and `:magick` (anything
  libvips decodes through ImageMagick). Any other loader is `:other`.
  Passing `:any` as the allow-list admits every format libvips can
  decode.

  """

  alias Image.Plug.Error

  @default_formats [:jpeg, :png, :webp, :avif, :heif, :gif]

  @known_formats @default_formats ++ [:tiff, :jxl, :jp2k, :svg, :pdf, :magick, :other]

  # libvips loader names, as they appear in a loader class name
  # (`VipsForeignLoadJpegBuffer` → "jpeg") or a loader nickname
  # (`jpegload_source` → "jpeg"), mapped to a format. UltraHDR JPEGs
  # from Android phones load through `uhdrload`. HEIF covers both
  # AVIF and HEIC and is refined separately.
  @loader_formats %{
    "jpeg" => :jpeg,
    "uhdr" => :jpeg,
    "png" => :png,
    "spng" => :png,
    "webp" => :webp,
    "gif" => :gif,
    "nsgif" => :gif,
    "heif" => :heif,
    "tiff" => :tiff,
    "jxl" => :jxl,
    "jp2k" => :jp2k,
    "svg" => :svg,
    "pdf" => :pdf,
    "pdfium" => :pdf,
    "poppler" => :pdf,
    "magick" => :magick,
    "magick6" => :magick,
    "magick7" => :magick
  }

  @content_types %{
    jpeg: "image/jpeg",
    png: "image/png",
    webp: "image/webp",
    avif: "image/avif",
    heif: "image/heic",
    gif: "image/gif",
    tiff: "image/tiff",
    jxl: "image/jxl",
    jp2k: "image/jp2",
    svg: "image/svg+xml",
    pdf: "application/pdf"
  }

  # ISO-BMFF major brands that mark a HEIF container as AVIF.
  @avif_brands ["avif", "avis"]

  @typedoc "A source image format."
  @type format ::
          :jpeg
          | :png
          | :webp
          | :avif
          | :heif
          | :gif
          | :tiff
          | :jxl
          | :jp2k
          | :svg
          | :pdf
          | :magick
          | :other

  @typedoc "An allow-list: a list of formats, or `:any` for every format."
  @type allow_list :: [format()] | :any

  # The values of `:fail_on` that `Image.open/2` takes.
  @failure_modes [:none, :truncated, :error, :warning]

  @doc """
  Returns the default allow-list of source formats.

  ### Returns

  * A list of format atoms.

  ### Example

      iex> Image.Plug.SourceFormat.default_formats()
      [:jpeg, :png, :webp, :avif, :heif, :gif]

  """
  @spec default_formats() :: [format(), ...]
  def default_formats do
    @default_formats
  end

  @doc """
  Identifies a source format from its first bytes.

  ### Arguments

  * `head` is a binary holding the start of the source. 4 KB is
    enough for every format in `t:format/0`.

  ### Returns

  * `{:ok, format}` when libvips recognises the bytes, or

  * `{:error, %Image.Plug.Error{tag: :unsupported_source_format}}`
    when it does not.

  ### Examples

      iex> Image.Plug.SourceFormat.sniff(<<0xFF, 0xD8, 0xFF, 0xE0, 0, 16, "JFIF", 0>>)
      {:ok, :jpeg}

      iex> Image.Plug.SourceFormat.sniff(~s(<svg xmlns="http://www.w3.org/2000/svg"></svg>))
      {:ok, :svg}

      iex> {:error, error} = Image.Plug.SourceFormat.sniff("not an image")
      iex> error.tag
      :unsupported_source_format

  """
  @spec sniff(binary()) :: {:ok, format()} | {:error, Error.t()}
  def sniff(head) when is_binary(head) do
    if tiff_magic?(head) do
      {:ok, :tiff}
    else
      sniff_with_libvips(head)
    end
  end

  defp sniff_with_libvips(head) do
    case Vix.Vips.Foreign.find_load_buffer(head) do
      {:ok, class_name} ->
        class_name
        |> loader_key_from_class()
        |> format_for_loader()
        |> refine_by_magic(head)
        |> then(&{:ok, &1})

      {:error, _reason} ->
        {:error,
         Error.new(:unsupported_source_format, "the source is not an image libvips recognises")}
    end
  end

  @doc """
  Identifies the format of an opened image from the loader libvips
  used.

  Reads only image headers, so it is safe to call before any pixels
  are decoded.

  ### Arguments

  * `image` is a `Vix.Vips.Image` returned by a libvips loader.

  ### Returns

  * `{:ok, format}`, or

  * `{:error, %Image.Plug.Error{tag: :unsupported_source_format}}`
    when the image carries no loader name.

  ### Example

      iex> image = Image.open!("test/fixtures/images/sample.png")
      iex> Image.Plug.SourceFormat.loaded(image)
      {:ok, :png}

  """
  @spec loaded(Vix.Vips.Image.t()) :: {:ok, format()} | {:error, Error.t()}
  def loaded(%Vix.Vips.Image{} = image) do
    case Vix.Vips.Image.header_value(image, "vips-loader") do
      {:ok, loader} when is_binary(loader) ->
        loader
        |> loader_key_from_nickname()
        |> format_for_loader()
        |> refine_heif_compression(image)
        |> then(&{:ok, &1})

      _other ->
        {:error, Error.new(:unsupported_source_format, "the source image carries no loader name")}
    end
  end

  @doc false
  # The `:fail_on` of a resolver's options, for `Image.open/2`.
  @spec fail_on(keyword()) :: {:ok, atom()} | {:error, Error.t()}
  def fail_on(options) do
    fail_on = Keyword.get(options, :fail_on, :truncated)

    if fail_on in @failure_modes do
      {:ok, fail_on}
    else
      {:error,
       Error.new(
         :invalid_option,
         "the resolver's :fail_on must be :none, :truncated, :error or :warning",
         details: %{fail_on: fail_on}
       )}
    end
  end

  @doc """
  Checks that the pixels of an opened image can be read.

  libvips reads only the header when it opens an image, so a file that
  is damaged or cut short can fail later, in whichever operation first
  needs a pixel. Reading one pixel here makes libvips decode the image,
  which it keeps in memory, so the render that follows does not decode
  it again.

  It finds a file that is cut short only when the image was opened with
  `fail_on: :truncated`, as the resolvers here open it. An image opened
  with `access: :sequential` is decoded as it is read, so damage further
  down such an image is not found.

  ### Arguments

  * `image` is a `t:Vix.Vips.Image.t/0` returned by a libvips loader.

  ### Returns

  * `:ok` when the pixels can be read, or

  * `{:error, %Image.Plug.Error{tag: :unsupported_source_format}}`
    when they cannot.

  ### Examples

      iex> image = Image.open!("test/fixtures/images/sample.jpg", fail_on: :truncated)
      iex> Image.Plug.SourceFormat.ensure_readable(image)
      :ok

      iex> <<half::binary-size(400), _rest::binary>> = File.read!("test/fixtures/images/sample.png")
      iex> image = Image.from_binary!(half, fail_on: :truncated)
      iex> {:error, error} = Image.Plug.SourceFormat.ensure_readable(image)
      iex> error.tag
      :unsupported_source_format

  """
  @spec ensure_readable(Vix.Vips.Image.t()) :: :ok | {:error, Error.t()}
  def ensure_readable(%Vix.Vips.Image{} = image) do
    case Vix.Vips.Operation.getpoint(image, 0, 0) do
      {:ok, _pixel} ->
        :ok

      {:error, reason} ->
        {:error,
         Error.new(:unsupported_source_format, "the source image is damaged or cut short",
           details: %{reason: inspect(reason)}
         )}
    end
  end

  @doc """
  Checks a format against an allow-list.

  ### Arguments

  * `format` is a `t:format/0`.

  * `allowed` is a `t:allow_list/0`.

  ### Returns

  * `:ok` when the format is allowed, or

  * `{:error, %Image.Plug.Error{tag: :unsupported_source_format}}`
    when it is not, or

  * `{:error, %Image.Plug.Error{tag: :invalid_option}}` when the
    allow-list is malformed.

  ### Examples

      iex> Image.Plug.SourceFormat.ensure_allowed(:png, [:jpeg, :png])
      :ok

      iex> {:error, error} = Image.Plug.SourceFormat.ensure_allowed(:svg, [:jpeg, :png])
      iex> error.tag
      :unsupported_source_format

      iex> Image.Plug.SourceFormat.ensure_allowed(:pdf, :any)
      :ok

  """
  @spec ensure_allowed(format(), allow_list()) :: :ok | {:error, Error.t()}
  def ensure_allowed(_format, :any) do
    :ok
  end

  def ensure_allowed(format, [_ | _] = allowed) do
    cond do
      not Enum.all?(allowed, &(&1 in @known_formats)) ->
        {:error, invalid_allow_list(allowed)}

      format in allowed ->
        :ok

      true ->
        {:error,
         Error.new(:unsupported_source_format, "the source format is not allowed",
           details: %{format: format, allowed: allowed}
         )}
    end
  end

  def ensure_allowed(_format, allowed) do
    {:error, invalid_allow_list(allowed)}
  end

  @doc """
  Returns the media type of a format.

  ### Arguments

  * `format` is a `t:format/0`.

  ### Returns

  * A media type string. Formats without a registered image type
    return `"application/octet-stream"`.

  ### Example

      iex> Image.Plug.SourceFormat.content_type(:avif)
      "image/avif"

  """
  @spec content_type(format()) :: String.t()
  def content_type(format) do
    Map.get(@content_types, format, "application/octet-stream")
  end

  defp invalid_allow_list(allowed) do
    Error.new(
      :invalid_option,
      ":formats must be :any or a non-empty list of #{inspect(@known_formats)}",
      details: %{formats: allowed}
    )
  end

  defp loader_key_from_class(class_name) do
    class_name
    |> String.replace_prefix("VipsForeignLoad", "")
    |> String.replace(~r/(Buffer|Source|File)$/, "")
    |> String.downcase()
  end

  defp loader_key_from_nickname(nickname) do
    nickname
    |> String.split("load", parts: 2)
    |> List.first()
  end

  defp format_for_loader(key) do
    Map.get(@loader_formats, key, :other)
  end

  # libvips cannot identify a TIFF from its first bytes: its check
  # opens the buffer with libtiff, which needs the image directory,
  # and libvips writes that after the pixels. Without ImageMagick it
  # finds no loader at all, so classic and BigTIFF are recognised by
  # their magic bytes. `loaded/1` confirms the format once libvips has
  # opened the file.
  defp tiff_magic?(<<"II", version, 0, _::binary>>) when version in [42, 43] do
    true
  end

  defp tiff_magic?(<<"MM", 0, version, _::binary>>) when version in [42, 43] do
    true
  end

  defp tiff_magic?(_head) do
    false
  end

  # A HEIF container is AVIF when its major brand says so.
  defp refine_by_magic(:heif, <<_size::binary-4, "ftyp", brand::binary-4, _::binary>>)
       when brand in @avif_brands do
    :avif
  end

  defp refine_by_magic(format, _head) do
    format
  end

  defp refine_heif_compression(:heif, image) do
    case Vix.Vips.Image.header_value(image, "heif-compression") do
      {:ok, "av1"} -> :avif
      _other -> :heif
    end
  end

  defp refine_heif_compression(format, _image) do
    format
  end
end
