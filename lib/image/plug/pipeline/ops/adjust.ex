defmodule Image.Plug.Pipeline.Ops.Adjust do
  @moduledoc """
  Tonal/colour adjustment operation. A consolidated bag of multiplier
  fields so that adjacent adjustments fold into one op during
  normalisation.

  The four strengths are multipliers. A value of `1.0` is a no-op; the
  normaliser drops the operation if every multiplier is `1.0`.

  * `:method` is what they multiply. With `:perceptual` the brightness is
    of the lightness and the saturation of the chroma, both in LCh, and
    the contrast is of the linear light. With `:encoded` they are the
    strengths of Cloudflare, which work on the pixel values as they are
    stored: see `Image.Plug.Pipeline.EncodedAdjust`.

  """

  @type t :: %__MODULE__{
          brightness: float(),
          contrast: float(),
          gamma: float(),
          saturation: float(),
          method: :perceptual | :encoded
        }

  defstruct brightness: 1.0,
            contrast: 1.0,
            gamma: 1.0,
            saturation: 1.0,
            method: :perceptual
end
