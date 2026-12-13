defmodule Image.Plug.Pipeline.Operations.Tint do
  @moduledoc """
  Single-colour tinted-monochrome operation.

  * `:color` is a 3-element `[r, g, b]` list of `0` to `255`.

  * `:method` is how the colour tints the image. With `:multiply` it
    multiplies the luminance, so white becomes the colour and black stays
    black (see `Image.tint/2`). `:display_p3` is imgix's `monochrome`, which
    lays the colour over the luminance: black stays black, white stays white,
    and the colour is at its purest where the light is half of white (see
    `Image.Plug.Pipeline.DisplayP3Adjust`).

  * `:strength` is the share of the tinted image in the result, from `0.0`
    to `1.0`. It applies to `:display_p3` only.

  imgix applies its tint between the gamma and the saturation. The normaliser
  moves one into the `:tint` of the `Image.Plug.Pipeline.Operations.Adjust` of the
  same stage for that.

  """

  @type t :: %__MODULE__{
          color: [non_neg_integer()],
          method: :multiply | :display_p3,
          strength: number()
        }

  defstruct color: [128, 128, 128],
            method: :multiply,
            strength: 1.0
end
