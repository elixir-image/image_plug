defmodule Image.Plug.Pipeline.Operations.Format do
  @moduledoc """
  Output format / encoder configuration. Lives on the pipeline rather
  than in the operation list — there is exactly one per pipeline.

  `:type` is the requested output format. Three types are settled when the
  image is encoded:

  * `:source` — the format of the source, whatever the client accepts.

  * `:auto` — the first of `:auto_types` that the request's `Accept` header
    names and libvips can write, and otherwise the format of the source, or
    `:unaccepted` when it is set.

  * `:png_or_jpeg` — PNG when the image has an alpha band and JPEG when it
    has none, whatever the source, as Cloudflare does.

  `:auto_types` are the types `:auto` may choose, in order of preference.
  The default, `[:avif, :webp]`, is what imgix, ImageKit and Cloudflare
  choose from; Cloudinary prefers JPEG XL to both. An animation keeps its
  frames, so of these only WebP is chosen for it.

  `:unaccepted` is the type encoded when the request's `Accept` header does
  not name the type asked for. `nil`, the default, encodes `:avif`, `:jxl`
  and `:webp` whatever the header says and lets `:auto` fall back to the
  format of the source. A type, such as `:png_or_jpeg` for Cloudflare, is
  encoded instead of an `:avif`, `:jxl` or `:webp` the header does not name,
  and instead of the source's format for `:auto`.

  Which one a URL that names no format gets is the provider's choice, as
  the CDNs differ in this. The encoder may substitute a fallback format and add a header noting the substitution
  (`:avif -> :webp` when libvips lacks AVIF support, `:jxl -> :webp` when it
  lacks JPEG XL, and `:gif -> :png` when it lacks GIF).

  `:matte` is the colour behind the transparent parts of an image in a
  format without transparency (JPEG).

  `:color_profile` is what becomes of a source with an ICC profile of its
  own, such as Display P3 or Adobe RGB. `:srgb`, the default, converts it to
  sRGB, so the response needs no profile. `:keep` leaves an RGB image in its
  own colours and writes its profile with it, whatever `:metadata` is. See
  `Image.Plug.Pipeline.ColorProfile`.

  `:anim?` is whether an animated source keeps its frames, which it does
  only when the output is GIF or WebP. `false` serves the first frame.

  `:frame` picks one frame of an animated source, as Cloudinary's `pg_`
  does: `1` is the first frame, `0` the last and `-1` the one before it. A
  number past either end keeps the animation; on a still image any frame
  but `1` is refused. `nil`, the default, picks none.

  `:progressive` is whether a JPEG is progressive. `nil` and `false`
  write a baseline JPEG and `true` a progressive one, and
  `{:above_pixels, limit}` writes a progressive JPEG only when the image
  has more than `limit` pixels, as imgix, Cloudflare and Cloudinary do by
  default. A PNG takes `true` as interlaced.

  `:chroma_subsampling` is how a JPEG samples its colour. `nil` leaves it to
  libvips, which halves it below quality 90. `:on` halves it (4:2:0), `:off`
  keeps it whole (4:4:4), and `:auto` is libvips' choice by quality.
  `:source` keeps it whole unless the source is a JPEG whose colour is
  sampled less, as Cloudinary does.

  `:compress_png` writes a PNG output as a JPEG when the image is opaque,
  and as a palette PNG otherwise, as imgix `auto=compress` does. It
  applies to a PNG named by `:type` and to one that `:source` or `:auto`
  resolves to. The default is `false`.

  `:palette_quality` is the quality, `1..100`, of the quantisation when a
  PNG is written as a palette (`lossy: true`): a lower quality keeps fewer
  colours. The default, `nil`, keeps as many as the palette holds.

  `:max_side` is the longest side the CDN serves in any format, or `nil` for
  none beyond the format's own. A larger output is refused, as Cloudinary
  refuses one over 65,500 pixels a side.

  """

  @type type ::
          :auto
          | :source
          | :png_or_jpeg
          | :avif
          | :jxl
          | :webp
          | :jpeg
          | :baseline_jpeg
          | :png
          | :gif
          | :tiff
          | :jp2
          | :pdf
          | :json

  @type metadata :: :copyright | :keep | :none
  @type color_profile :: :srgb | :keep
  @type compression :: nil | :fast
  @type chroma_subsampling :: nil | :auto | :on | :off | :source

  @type t :: %__MODULE__{
          type: type(),
          quality: 1..100,
          metadata: metadata(),
          color_profile: color_profile(),
          anim?: boolean(),
          frame: nil | integer(),
          dpr: number(),
          compression: compression(),
          scq_quality: nil | 1..100,
          lossy: nil | boolean(),
          progressive: nil | boolean() | {:above_pixels, pos_integer()},
          chroma_subsampling: chroma_subsampling(),
          matte: String.t(),
          auto_types: [:avif | :jxl | :webp],
          unaccepted: nil | type(),
          compress_png: boolean(),
          palette_quality: nil | 1..100,
          max_side: nil | pos_integer()
        }

  defstruct type: :auto,
            quality: 85,
            metadata: :copyright,
            color_profile: :srgb,
            anim?: true,
            frame: nil,
            dpr: 1,
            compression: nil,
            scq_quality: nil,
            lossy: nil,
            progressive: nil,
            chroma_subsampling: nil,
            matte: "white",
            auto_types: [:avif, :webp],
            unaccepted: nil,
            compress_png: false,
            palette_quality: nil,
            max_side: nil
end
