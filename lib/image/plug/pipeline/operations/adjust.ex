defmodule Image.Plug.Pipeline.Operations.Adjust do
  @moduledoc """
  Tonal/colour adjustment operation. A consolidated bag of multiplier
  fields so that adjacent adjustments fold into one operation during
  normalisation.

  The four strengths are multipliers. A value of `1.0` is a no-operation; the
  normaliser drops the operation if every multiplier is `1.0`.

  * `:method` is what they multiply. With `:perceptual` the brightness is
    of the lightness and the saturation of the chroma, both in LCh, and
    the contrast is of the linear light. The others are the strengths of a
    CDN, which work on the pixel values as they are stored: `:encoded` is
    Cloudflare's (see `Image.Plug.Pipeline.EncodedAdjust`), `:display_p3`
    is imgix's (see `Image.Plug.Pipeline.DisplayP3Adjust`) and `:hsl` is
    Cloudinary's (see `Image.Plug.Pipeline.HslAdjust`). `:luma` is `:hsl`
    with the saturation of Cloudinary's `e_grayscale`.

  * `:tint` is an `Image.Plug.Pipeline.Operations.Tint` to apply between the gamma
    and the saturation, and `:sepia` an `Image.Plug.Pipeline.Operations.Sepia` to
    apply after all four. They are for `:display_p3` only, and the normaliser
    sets them.

  """

  alias Image.Plug.Pipeline.Operations

  @type t :: %__MODULE__{
          brightness: float(),
          contrast: float(),
          gamma: float(),
          saturation: float(),
          method: :perceptual | :encoded | :display_p3 | :hsl | :luma,
          tint: Operations.Tint.t() | nil,
          sepia: Operations.Sepia.t() | nil
        }

  defstruct brightness: 1.0,
            contrast: 1.0,
            gamma: 1.0,
            saturation: 1.0,
            method: :perceptual,
            tint: nil,
            sepia: nil
end
