defmodule Image.Plug.Pipeline.Operations.Blur do
  @moduledoc """
  Gaussian blur operation.

  * `:sigma` is the standard deviation in pixels, derived from the
    provider's own blur parameter. `0.0` is no blur.

  * `:mask` is `:short`, the mask `Image.blur/2` uses by default, which
    is cut off early and so blurs a little less than `:sigma` says, or
    `:full`, a true gaussian.

  * `:light` is `:encoded`, to blur the pixel values as they are stored,
    or `:linear`, to blur the light they stand for, which keeps bright
    areas brighter.

  * `:edges` is what the blur sees beyond the edge of the image: `:copy`
    for the edge pixels repeated, or `:mirror` for the image reflected.

  """

  @type t :: %__MODULE__{
          sigma: float(),
          mask: :short | :full,
          light: :encoded | :linear,
          edges: :copy | :mirror
        }

  defstruct sigma: 0.0, mask: :short, light: :encoded, edges: :copy
end
