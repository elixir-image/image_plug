defmodule Image.Plug.Pipeline.Operations.Format do
  @moduledoc """
  Output format / encoder configuration. Lives on the pipeline rather
  than in the operation list — there is exactly one per pipeline.

  `:type` is the requested output format. Two types are settled when the
  image is encoded:

  * `:source` — the format of the source, whatever the client accepts.

  * `:auto` — AVIF or WebP when the request's `Accept` header names one,
    and otherwise the format of the source.

  Which one a URL that names no format gets is the provider's choice, as
  the CDNs differ in this. The encoder may substitute a fallback format and add a header noting the substitution
  (currently only `:avif -> :webp` when libvips lacks AVIF support).

  `:matte` is the colour behind the transparent parts of an image in a
  format without transparency (JPEG).

  `:color_profile` is what becomes of a source with an ICC profile of its
  own, such as Display P3 or Adobe RGB. `:srgb`, the default, converts it to
  sRGB, so the response needs no profile. `:keep` leaves an RGB image in its
  own colours and writes its profile with it, whatever `:metadata` is. See
  `Image.Plug.Pipeline.ColorProfile`.

  `:progressive` is whether a JPEG is progressive. `nil` and `false`
  write a baseline JPEG and `true` a progressive one, and
  `{:above_pixels, limit}` writes a progressive JPEG only when the image
  has more than `limit` pixels, as imgix, Cloudflare and Cloudinary do by
  default. A PNG takes `true` as interlaced.

  """

  @type type ::
          :auto
          | :source
          | :avif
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
  @type chroma_subsampling :: nil | :auto | :on | :off

  @type t :: %__MODULE__{
          type: type(),
          quality: 1..100,
          metadata: metadata(),
          color_profile: color_profile(),
          anim?: boolean(),
          dpr: number(),
          compression: compression(),
          scq_quality: nil | 1..100,
          lossy: nil | boolean(),
          progressive: nil | boolean() | {:above_pixels, pos_integer()},
          chroma_subsampling: chroma_subsampling(),
          matte: String.t()
        }

  defstruct type: :auto,
            quality: 85,
            metadata: :copyright,
            color_profile: :srgb,
            anim?: true,
            dpr: 1,
            compression: nil,
            scq_quality: nil,
            lossy: nil,
            progressive: nil,
            chroma_subsampling: nil,
            matte: "white"
end
