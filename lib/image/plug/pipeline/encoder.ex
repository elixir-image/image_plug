defmodule Image.Plug.Pipeline.Encoder do
  @moduledoc """
  Serialises a transformed `Vix.Vips.Image` into bytes for the HTTP
  response.

  Returns `{:ok, body, content_type}` where `body` is one of:

  * `{:stream, Enumerable.t()}` — preferred. Backed by
    `Image.stream/2`, which wraps `Vix.Vips.Image.write_to_stream/2`
    so libvips emits encoded bytes chunk-by-chunk.

  * `{:bytes, iodata()}` — fallback for callers that need the
    response fully buffered (HEAD requests, hosts that disable
    chunked transfer, the `format=json` output).

  ### Canonical streaming pipeline

  The full source-to-client chain mirrors the canonical shape
  documented in the
  [`Image` library's stream test suite](https://github.com/kipcole9/image/blob/main/test/stream_image_test.exs):

      path
      |> File.stream!(2048, [])      # Image.Plug.SourceResolver.File
      |> Image.open()                # ditto
      |> ...transforms...            # Image.Plug.Pipeline.Interpreter
      |> Image.stream!(suffix: ext)  # this module's `:stream` body, via Image.stream/2
      |> Enum.reduce_while(conn, fn chunk, conn ->
           case Plug.Conn.chunk(conn, chunk) do
             {:ok, conn}      -> {:cont, conn}
             {:error, :closed} -> {:halt, conn}
           end
         end)                        # Image.Plug's chunked send

  `Image.write(image, conn, suffix: ext)` does the chunked-write
  loop internally and is functionally identical to that
  `reduce_while` block. We keep the loop in our own plug so we
  retain explicit control over the conn for header manipulation,
  error fallbacks, and telemetry.

  ### Format support

  Supports JPEG (baseline + progressive), PNG, WebP, AVIF, JPEG XL,
  TIFF, JP2, GIF, PDF, the Accept-driven `:auto` selection, the source's own
  format (`:source`), and the small `:json` metadata endpoint.

  ### AVIF and JPEG XL fallback

  If libvips lacks AVIF write support, requests for `format=avif`
  encode to WebP and the response is tagged with the
  `x-image-plug-format-fallback: avif->webp` header. JPEG XL does the
  same, tagged `jxl->webp`: the libvips that `vix` ships precompiled
  cannot write it. The plug
  forwards the header set by the encoder. Detection runs once, when
  `Image.Plug.Renderer` starts, via `Image.Plug.Capabilities.probe/0`.

  ### The largest side a format takes

  AVIF takes at most 16384 pixels a side, WebP 16383, JPEG 65500 and GIF
  65535. An image with a longer side is refused with `:output_too_large`
  when the request names the format. When `:auto` has chosen it, the image
  is encoded to WebP or to the source's own format if that takes it, and
  the response is tagged as above, for example `avif->jpeg`.

  """

  alias Image.Plug.{Capabilities, Error}
  alias Image.Plug.Pipeline.{Frames, Operations}

  # The most pixels a side that each format's writer takes, found by trying
  # with libvips 8.18. libjpeg stops short of the 65535 its format allows.
  # A format not listed has no limit that a render can reach.
  @max_sides %{avif: 16_384, webp: 16_383, jpeg: 65_500, baseline_jpeg: 65_500, gif: 65_535}

  @typedoc """
  The encoded body. Streaming form is preferred; the bytes form is
  used when buffering is requested or required.

  """
  @type body :: {:stream, Enumerable.t()} | {:bytes, iodata()}

  @typedoc """
  Optional response headers the plug should add. Keys are lowercase
  binaries.

  """
  @type extra_headers :: [{String.t(), String.t()}]

  @doc """
  Encodes the working image according to the pipeline's `Operations.Format`.

  ### Arguments

  * `image` is the transformed `Vix.Vips.Image`.

  * `format` is the pipeline's `Image.Plug.Pipeline.Operations.Format`
    struct. The encoder reads `:type`, `:quality`, and `:metadata`.

  * `encode_options` is a keyword list of options.

  ### Options

  * `:buffer` — `:stream` (default) or `:bytes`. Controls whether the
    body is returned as a stream or as buffered iodata. The `:json`
    output is always buffered regardless of this setting.

  * `:source_content_type` — the source image's MIME type. Decides the
    format for `:source`, and for `:auto` when neither AVIF nor WebP is
    acceptable.

  * `:source_chroma_subsampling` — how the source JPEG samples its colour,
    as libvips reads it (`"4:2:0"`, `"4:4:4"` and so on), or `nil` for a
    source of another format. Decides a `:chroma_subsampling` of `:source`.

  * `:accept` — the request's `Accept` header value (a single string
    or `nil`). Used by the `:auto` selector to negotiate the output
    format.

  ### Returns

  * `{:ok, body, content_type}` on success.

  * `{:ok, body, content_type, extra_headers}` when the encoder
    needs to add response headers (currently only the format it fell
    back to).

  * `{:error, %Image.Plug.Error{tag: :output_too_large}}` when the image
    has a side longer than the format takes, or

  * `{:error, %Image.Plug.Error{}}` on encode failure.

  ### Example

      iex> image = Image.new!(8, 8, color: :red)
      iex> format = %Image.Plug.Pipeline.Operations.Format{type: :png}
      iex> {:ok, {:bytes, bytes}, content_type} =
      ...>   Image.Plug.Pipeline.Encoder.encode(image, format, buffer: :bytes)
      iex> content_type
      "image/png"
      iex> binary_part(IO.iodata_to_binary(bytes), 1, 3)
      "PNG"

  """
  @spec encode(Vix.Vips.Image.t(), Operations.Format.t(), keyword()) ::
          {:ok, body(), String.t()}
          | {:ok, body(), String.t(), extra_headers()}
          | {:error, Error.t()}
  def encode(image, format, encode_options \\ [])

  # ---------- :auto and :source ----------

  def encode(%Vix.Vips.Image{} = image, %Operations.Format{type: :auto} = format, encode_options) do
    accept = Keyword.get(encode_options, :accept)
    source_content_type = Keyword.get(encode_options, :source_content_type)
    animated? = Keyword.get(encode_options, :animated, Frames.animated?(image))
    chosen = negotiated_type(format, accept, source_content_type, animated?)
    candidates = auto_candidates(format, chosen, accept, source_content_type)
    type = Enum.find(candidates, chosen, &takes_sides?(&1, image))

    image
    |> encode(%{format | type: type, unaccepted: nil}, encode_options)
    |> tag_fallback(chosen, type)
  end

  def encode(
        %Vix.Vips.Image{} = image,
        %Operations.Format{type: :png_or_jpeg} = format,
        encode_options
      ) do
    type = png_or_jpeg(image)
    encode(image, %{format | type: type}, encode_options)
  end

  # A type the `Accept` header does not name is replaced by `:unaccepted`.
  def encode(
        %Vix.Vips.Image{} = image,
        %Operations.Format{type: type, unaccepted: unaccepted} = format,
        encode_options
      )
      when type in [:avif, :jxl, :webp] and not is_nil(unaccepted) do
    accept = Keyword.get(encode_options, :accept)

    if accepts?(accept, type) do
      encode(image, %{format | unaccepted: nil}, encode_options)
    else
      encode(image, %{format | type: unaccepted, unaccepted: nil}, encode_options)
    end
  end

  def encode(
        %Vix.Vips.Image{} = image,
        %Operations.Format{type: :source} = format,
        encode_options
      ) do
    type = source_format(Keyword.get(encode_options, :source_content_type))
    encode(image, %{format | type: type}, encode_options)
  end

  # ---------- :avif (with soft fallback) ----------

  def encode(%Vix.Vips.Image{} = image, %Operations.Format{type: :avif} = format, encode_options) do
    if Capabilities.avif_write?() do
      do_encode_raster(image, format, encode_options)
    else
      fallback = %{format | type: :webp}

      case do_encode_raster(image, fallback, encode_options) do
        {:ok, body, content_type} ->
          {:ok, body, content_type, [{"x-image-plug-format-fallback", "avif->webp"}]}

        {:error, _} = error ->
          error
      end
    end
  end

  # ---------- :jxl (with soft fallback) ----------

  def encode(%Vix.Vips.Image{} = image, %Operations.Format{type: :jxl} = format, encode_options) do
    if Capabilities.jxl_write?() do
      do_encode_raster(image, format, encode_options)
    else
      image
      |> do_encode_raster(%{format | type: :webp}, encode_options)
      |> tag_fallback(:jxl, :webp)
    end
  end

  # ---------- :gif (with soft fallback) ----------

  def encode(%Vix.Vips.Image{} = image, %Operations.Format{type: :gif} = format, encode_options) do
    if Capabilities.gif_write?() do
      do_encode_raster(image, format, encode_options)
    else
      image
      |> do_encode_raster(%{format | type: :png}, encode_options)
      |> tag_fallback(:gif, :png)
    end
  end

  # ---------- raster formats ----------

  # imgix `auto=compress` writes an opaque PNG as a JPEG and quantises one
  # with transparency to a palette (measured on the live CDN, 2026-12-13).
  def encode(
        %Vix.Vips.Image{} = image,
        %Operations.Format{type: :png, compress_png: true} = format,
        encode_options
      ) do
    encode(image, compressed_png(format, Image.has_alpha?(image)), encode_options)
  end

  def encode(%Vix.Vips.Image{} = image, %Operations.Format{type: type} = format, encode_options)
      when type in [:jpeg, :baseline_jpeg, :png, :webp, :gif, :tiff, :jp2, :pdf] do
    do_encode_raster(image, format, encode_options)
  end

  # ---------- json ----------

  def encode(%Vix.Vips.Image{} = image, %Operations.Format{type: :json}, _encode_options) do
    body = %{
      "width" => Image.width(image),
      "height" => Image.height(image),
      "bands" => Image.bands(image),
      "has_alpha" => Image.has_alpha?(image)
    }

    iodata = :json.encode(body)
    {:ok, {:bytes, iodata}, "application/json"}
  end

  def encode(_image, %Operations.Format{type: type}, _encode_options) do
    {:error,
     Error.new(:unsupported_output_format, "encoder does not support this format",
       details: %{requested: type}
     )}
  end

  # ---------- raster encode helper ----------

  @doc """
  Chooses the format `format=auto` (and each provider's equivalent)
  encodes to, from the request's `Accept` header and the source's
  content type.

  The first of `types` that the `Accept` header names and libvips can
  write is chosen, and otherwise the source's own format, as
  `source_format/1` gives it. A type with a quality of 0
  (`image/avif;q=0`) is refused, so it is not chosen; any other quality
  is ignored, as the CDNs ignore it. Wildcards such as `*/*` and
  `image/*` choose none: a browser that cannot decode AVIF still sends
  them.

  ### Arguments

  * `accept` is the request's `Accept` header, or `nil`. Several headers
    are joined with commas.

  * `source_content_type` is the source image's content type, or `nil`
    for JPEG.

  * `types` is the list of types to choose from, in order of preference.
    The default is `[:avif, :webp]`; Cloudinary's is `[:jxl, :avif, :webp]`.

  ### Returns

  * `:avif`, `:jxl`, `:webp`, `:png`, `:gif` or `:jpeg`.

  ### Examples

      iex> Image.Plug.Pipeline.Encoder.auto_format("image/webp,*/*", "image/jpeg")
      :webp

      iex> Image.Plug.Pipeline.Encoder.auto_format("image/webp;q=0,*/*", "image/png")
      :png

  """
  @spec auto_format(String.t() | nil, String.t() | nil, [:avif | :jxl | :webp]) ::
          :avif | :jxl | :webp | :png | :gif | :jpeg
  def auto_format(accept, source_content_type, types \\ [:avif, :webp]) do
    case first_acceptable(types, accept) do
      nil -> source_format(source_content_type)
      type -> type
    end
  end

  # What `:auto` encodes to: `auto_format/3`, with `:unaccepted` in place of
  # the source's format when the header names none of the types. An
  # animation is only ever a type that keeps its frames, as libvips writes
  # AVIF and JPEG XL as still images.
  defp negotiated_type(%Operations.Format{} = format, accept, source_content_type, animated?) do
    types = auto_types(format.auto_types, animated?)

    case first_acceptable(types, accept) do
      nil -> unaccepted_or_source(format.unaccepted, source_content_type)
      type -> type
    end
  end

  defp auto_types(types, true = _animated?) do
    Enum.filter(types, &Frames.animates?/1)
  end

  defp auto_types(types, false = _animated?) do
    types
  end

  defp unaccepted_or_source(nil, source_content_type) do
    source_format(source_content_type)
  end

  defp unaccepted_or_source(unaccepted, _source_content_type) do
    unaccepted
  end

  # The first type that the header names and that libvips can write.
  defp first_acceptable(types, accept) do
    accepted = accepted_types(accept || "")

    Enum.find(types, fn type ->
      written_type(type) == type and "image/#{type}" in accepted
    end)
  end

  # The types `:auto` may encode to, in order, when the image is too large for
  # the one it chose. WebP is tried only where the header allows it.
  defp auto_candidates(%Operations.Format{unaccepted: nil}, chosen, _accept, source_content_type) do
    [chosen, :webp, source_format(source_content_type)]
  end

  defp auto_candidates(%Operations.Format{unaccepted: unaccepted}, chosen, accept, _source) do
    if accepts?(accept, :webp) do
      [chosen, :webp, unaccepted]
    else
      [chosen, unaccepted]
    end
  end

  defp accepts?(accept, type) do
    "image/#{type}" in accepted_types(accept || "")
  end

  defp compressed_png(format, true) do
    %{format | lossy: true, compress_png: false}
  end

  defp compressed_png(format, false) do
    %{format | type: :jpeg, compress_png: false}
  end

  defp png_or_jpeg(image) do
    if Image.has_alpha?(image) do
      :png
    else
      :jpeg
    end
  end

  # The media types an `Accept` header names, less those it refuses with a
  # quality of 0.
  defp accepted_types(accept) do
    for entry <- String.split(accept, ","),
        [type | parameters] =
          entry
          |> String.downcase()
          |> String.split(";"),
        not Enum.any?(parameters, &zero_quality?/1) do
      String.trim(type)
    end
  end

  defp zero_quality?(parameter) do
    Regex.match?(~r/\A\s*q=0(\.0*)?\s*\z/, parameter)
  end

  @doc """
  Returns the most pixels a side of an image may have in a format.

  ### Arguments

  * `type` is an output format, such as `:jpeg`, or `nil`.

  ### Returns

  * A positive integer, or

  * `:infinity` for a format, or `nil`, with no limit a render can
    reach.

  ### Examples

      iex> Image.Plug.Pipeline.Encoder.max_side(:webp)
      16383

      iex> Image.Plug.Pipeline.Encoder.max_side(:png)
      :infinity

  """
  @spec max_side(Operations.Format.type() | nil) :: pos_integer() | :infinity
  def max_side(type) do
    Map.get(@max_sides, type, :infinity)
  end

  @doc """
  Returns the format a source is encoded to when the output keeps the
  source's own format.

  An SVG becomes a PNG, which keeps its transparency, as does a GIF when
  libvips cannot write GIF. A source in a format that browsers do not all
  show, such as HEIC or TIFF, becomes a JPEG.

  ### Arguments

  * `source_content_type` is the source image's content type, or `nil`
    when it is not known.

  ### Returns

  * `:jpeg`, `:png`, `:webp`, `:avif` or `:gif`.

  ### Examples

      iex> Image.Plug.Pipeline.Encoder.source_format("image/webp")
      :webp

      iex> Image.Plug.Pipeline.Encoder.source_format("image/svg+xml")
      :png

      iex> Image.Plug.Pipeline.Encoder.source_format(nil)
      :jpeg

  """
  @spec source_format(String.t() | nil) :: :jpeg | :png | :webp | :avif | :gif
  def source_format("image/png") do
    :png
  end

  def source_format("image/webp") do
    :webp
  end

  def source_format("image/avif") do
    :avif
  end

  def source_format("image/gif") do
    if Capabilities.gif_write?() do
      :gif
    else
      :png
    end
  end

  def source_format("image/svg+xml") do
    :png
  end

  def source_format(_other) do
    :jpeg
  end

  # The type an output is encoded to. `Image.Plug` puts it in the cache key,
  # so the key names the format of the body, or the one it fell back from
  # when the image was too large for it.
  # `animated?` is whether the result keeps the frames of an animation.
  @doc false
  def output_type(format, accept, source_content_type, animated? \\ false)

  def output_type(
        %Operations.Format{type: :auto} = format,
        accept,
        source_content_type,
        animated?
      ) do
    negotiated_type(format, accept, source_content_type, animated?)
  end

  def output_type(%Operations.Format{type: :source}, _accept, source_content_type, _animated?) do
    source_format(source_content_type)
  end

  def output_type(
        %Operations.Format{type: type, unaccepted: unaccepted},
        accept,
        _source,
        _animated?
      )
      when type in [:avif, :jxl, :webp] and not is_nil(unaccepted) do
    if accepts?(accept, type) do
      type
    else
      unaccepted
    end
  end

  def output_type(%Operations.Format{type: type}, _accept, _source_content_type, _animated?) do
    type
  end

  # The type written for one that libvips may lack, so that the cache key
  # names the format of the body whichever libvips the server has.
  @doc false
  def written_type(:avif) do
    if Capabilities.avif_write?() do
      :avif
    else
      :webp
    end
  end

  def written_type(:jxl) do
    if Capabilities.jxl_write?() do
      :jxl
    else
      :webp
    end
  end

  def written_type(:gif) do
    if Capabilities.gif_write?() do
      :gif
    else
      :png
    end
  end

  def written_type(type) do
    type
  end

  defp tag_fallback({:ok, body, content_type}, chosen, type) when chosen != type do
    {:ok, body, content_type, [{"x-image-plug-format-fallback", "#{chosen}->#{type}"}]}
  end

  defp tag_fallback(result, _chosen, _type) do
    result
  end

  defp do_encode_raster(image, %Operations.Format{} = format, encode_options) do
    buffer = Keyword.get(encode_options, :buffer, :stream)

    with {:ok, image} <- frames_for(image, format.type),
         {suffix, content_type, write_options} =
           format_settings(settle(format, image, encode_options)),
         :ok <- check_sides(image, format) do
      case flatten_and_prepare(image, suffix, format) do
        {:ok, prepared} ->
          encode_buffered_or_streamed(prepared, suffix, content_type, write_options, buffer)

        {:error, reason} ->
          {:error, encode_error(reason)}
      end
    end
  end

  # Reads only the header, so it runs before libvips computes any pixels.
  defp check_sides(image, %Operations.Format{type: type} = format) do
    max_side = served_side(format)

    if max(Image.width(image), Frames.frame_height(image)) <= max_side do
      :ok
    else
      width = Image.width(image)
      height = Frames.frame_height(image)

      {:error,
       Error.new(
         :output_too_large,
         "the requested output of #{width}x#{height} pixels is over the #{max_side} pixels " <>
           "a side served as #{type}",
         details: %{width: width, height: height, max_side: max_side, type: type}
       )}
    end
  end

  # `:infinity`, like every atom, compares greater than any number.
  defp takes_sides?(type, image) do
    max(Image.width(image), Frames.frame_height(image)) <= max_side(type)
  end

  # `:infinity` is the larger in `min/2` too, so it
  # keeps the CDN's limit over a format without one.
  defp served_side(%Operations.Format{type: type, max_side: nil}) do
    max_side(type)
  end

  defp served_side(%Operations.Format{type: type, max_side: limit}) do
    min(limit, max_side(type))
  end

  # GIF and WebP keep the frames of an animation; any other type is written
  # from the first frame, which is what an AVIF decoder would show.
  defp frames_for(image, type) do
    if Frames.animates?(type) do
      {:ok, image}
    else
      Frames.first(image)
    end
  end

  defp flatten_and_prepare(image, suffix, format) do
    with {:ok, opaque} <- flatten_for(suffix, image, format.matte) do
      prepare_metadata(opaque, format.metadata)
    end
  end

  # JPEG has no alpha band, so transparency (a transparent source, or the
  # corners a rotation exposes) is flattened onto the matte colour rather than dropped to whatever colour lies under it.
  defp flatten_for(".jpg", image, matte) do
    if Image.has_alpha?(image) do
      Image.flatten(image, background: matte)
    else
      {:ok, image}
    end
  end

  defp flatten_for(_suffix, image, _matte) do
    {:ok, image}
  end

  # The stream encodes as it is consumed, so a libvips failure part-way
  # raises in the consumer. `Image.Plug.Renderer` answers that with an
  # error before the first chunk, and aborts the response after it.
  defp encode_buffered_or_streamed(image, suffix, content_type, write_options, :stream) do
    case Image.stream(image, [{:suffix, suffix} | write_options]) do
      {:ok, stream} -> {:ok, {:stream, stream}, content_type}
      {:error, reason} -> {:error, encode_error(reason)}
    end
  end

  defp encode_buffered_or_streamed(image, suffix, content_type, write_options, :bytes) do
    case Image.write(image, :memory, [{:suffix, suffix} | write_options]) do
      {:ok, bytes} -> {:ok, {:bytes, bytes}, content_type}
      {:error, reason} -> {:error, encode_error(reason)}
    end
  end

  defp format_settings(%Operations.Format{type: :jpeg} = f) do
    {".jpg", "image/jpeg",
     [quality: f.quality]
     |> append_progressive(f.progressive)
     |> append_chroma_subsampling(f.chroma_subsampling)
     |> append_strip_metadata(f.metadata)}
  end

  defp format_settings(%Operations.Format{type: :baseline_jpeg} = f) do
    {".jpg", "image/jpeg",
     [quality: f.quality, progressive: false]
     |> append_chroma_subsampling(f.chroma_subsampling)
     |> append_strip_metadata(f.metadata)}
  end

  defp format_settings(%Operations.Format{type: :png} = f) do
    {".png", "image/png",
     []
     |> append_progressive(f.progressive)
     |> append_lossy(f.lossy)
     |> append_palette_quality(f.palette_quality)
     |> append_strip_metadata(f.metadata)}
  end

  defp format_settings(%Operations.Format{type: :webp} = f) do
    {".webp", "image/webp",
     [quality: f.quality]
     |> append_lossy(f.lossy)
     |> append_strip_metadata(f.metadata)}
  end

  defp format_settings(%Operations.Format{type: :avif} = f) do
    {".avif", "image/avif",
     [quality: f.quality]
     |> append_lossy(f.lossy)
     |> append_chroma_subsampling(f.chroma_subsampling)
     |> append_strip_metadata(f.metadata)}
  end

  # JPEG XL. libvips writes it only when built with `libjxl`; check with
  # `Image.Plug.Capabilities.jxl_write?/0`. `Image.stream/2` writes it to
  # memory first, as libvips cannot write it to a stream.
  defp format_settings(%Operations.Format{type: :jxl} = f) do
    {".jxl", "image/jxl",
     [quality: f.quality]
     |> append_lossy(f.lossy)
     |> append_strip_metadata(f.metadata)}
  end

  # GIF — single-frame export. libvips' GIF writer ignores `quality`
  # (GIF is palette-based, not DCT/quality-based) so it's not
  # forwarded.
  defp format_settings(%Operations.Format{type: :gif} = f) do
    {".gif", "image/gif", append_strip_metadata([], f.metadata)}
  end

  # TIFF — required by IIIF for archival workflows. libvips'
  # TIFF writer accepts a `:compression` option (`:lzw`, `:deflate`,
  # `:jpeg`, `:none`); default is LZW which gives a good size/CPU
  # trade-off for non-photo content.
  defp format_settings(%Operations.Format{type: :tiff} = f) do
    {".tif", "image/tiff",
     [compression: tiff_compression(f.compression), quality: f.quality]
     |> append_strip_metadata(f.metadata)}
  end

  # JPEG 2000 — required by IIIF Compliance Level 2. Available
  # only when libvips was built with `libopenjp2` (true on most
  # modern bookworm builds; check via `Image.Plug.Capabilities`).
  defp format_settings(%Operations.Format{type: :jp2} = f) do
    {".jp2", "image/jp2",
     [quality: f.quality]
     |> append_strip_metadata(f.metadata)}
  end

  # PDF — single-page export. Useful for IIIF document servers; not
  # appropriate for general image CDNs. libvips uses Cairo to write
  # PDF, available on most Linux builds.
  defp format_settings(%Operations.Format{type: :pdf} = f) do
    {".pdf", "application/pdf", append_strip_metadata([], f.metadata)}
  end

  defp tiff_compression(:fast) do
    :lzw
  end

  defp tiff_compression(nil) do
    :lzw
  end

  defp tiff_compression(other) when is_atom(other) do
    other
  end

  # `{:above_pixels, limit}` is a JPEG rule of the CDNs: a progressive JPEG
  # only for an image of more than `limit` pixels, and nothing for another
  # format.
  defp settle(format, image, encode_options) do
    format
    |> settle_progressive(image)
    |> settle_chroma(Keyword.get(encode_options, :source_chroma_subsampling))
  end

  # libvips halves the colour of a JPEG (4:2:0), or keeps it whole.
  defp settle_chroma(%Operations.Format{chroma_subsampling: :source} = format, sampling) do
    if is_nil(sampling) or sampling == "4:4:4" do
      %{format | chroma_subsampling: :off}
    else
      %{format | chroma_subsampling: :on}
    end
  end

  defp settle_chroma(format, _sampling) do
    format
  end

  defp settle_progressive(%Operations.Format{progressive: {:above_pixels, limit}} = format, image) do
    if format.type == :jpeg do
      %{format | progressive: Image.width(image) * Image.height(image) > limit}
    else
      %{format | progressive: nil}
    end
  end

  defp settle_progressive(format, _image) do
    format
  end

  defp append_progressive(opts, nil) do
    opts
  end

  defp append_progressive(opts, value) when is_boolean(value) do
    opts ++ [progressive: value]
  end

  defp append_lossy(opts, nil) do
    opts
  end

  defp append_lossy(opts, value) when is_boolean(value) do
    opts ++ [lossy: value]
  end

  defp append_palette_quality(opts, nil) do
    opts
  end

  defp append_palette_quality(opts, quality) do
    opts ++ [quality: quality]
  end

  defp append_chroma_subsampling(opts, nil) do
    opts
  end

  defp append_chroma_subsampling(opts, mode) when mode in [:auto, :on, :off] do
    opts ++ [chroma_subsampling: mode]
  end

  # `:copyright` metadata is materialised by `prepare_metadata/2`
  # before encoding (`Image.minimize_metadata/2` rewrites only the
  # copyright field onto the image), so the encoder asks libvips
  # to preserve everything that survives.
  defp append_strip_metadata(opts, :keep) do
    opts
  end

  defp append_strip_metadata(opts, :none) do
    opts ++ [strip_metadata: true]
  end

  defp append_strip_metadata(opts, :copyright) do
    opts
  end

  # `:copyright` runs `Image.minimize_metadata/2` with a `:keep`
  # list so the encoded output retains only the copyright field.
  # `:keep` and `:none` need no pre-encode mutation — libvips
  # handles them via the `strip_metadata` write option.
  defp prepare_metadata(image, :keep) do
    {:ok, image}
  end

  defp prepare_metadata(image, :none) do
    {:ok, image}
  end

  # Always preserve orientation alongside copyright — otherwise
  # an image stored with `EXIF Orientation = 6` would deliver
  # rotated incorrectly through the plug. Callers who want every
  # tag stripped (including orientation) should pass
  # `metadata=:none`.
  #
  # `Image.minimize_metadata/2` returns an error for an EXIF blob it
  # cannot read. Any such failure falls back to stripping every tag
  # except orientation, so a malformed EXIF blob can never carry GPS or
  # other personal data through to the response.
  defp prepare_metadata(image, :copyright) do
    # `Image.minimize_metadata/2`'s `:keep` list reads from the
    # source EXIF blob, but `Image.set_orientation/2` mutates a
    # live header field that isn't part of that blob. Snapshot
    # the live `orientation` header before minimisation and
    # restore it after so an explicit `or=N`-driven override
    # survives the metadata strip.
    orientation = read_live_orientation(image)

    case Image.minimize_metadata(image, keep: [:copyright, :orientation]) do
      {:ok, prepared} -> restore_orientation(prepared, orientation)
      {:error, _} -> strip_all_but_orientation(image, orientation)
    end
  end

  defp strip_all_but_orientation(image, orientation) do
    with {:ok, stripped} <- Image.remove_metadata(image) do
      restore_orientation(stripped, orientation)
    end
  end

  defp read_live_orientation(image) do
    case Vix.Vips.Image.header_value(image, "orientation") do
      {:ok, n} when is_integer(n) -> n
      _ -> nil
    end
  end

  defp restore_orientation(image, nil) do
    {:ok, image}
  end

  defp restore_orientation(image, orientation) when is_integer(orientation) do
    Image.set_orientation(image, orientation)
  end

  defp encode_error(%Image.Error{message: message}) do
    Error.new(:pipeline_failed, "encode failed", details: %{reason: message})
  end
end
