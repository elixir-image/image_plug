defmodule Image.Plug.Pipeline.Operations.Vignette do
  @moduledoc """
  Vignette operation. Fades the image to transparency towards its edges,
  along a soft-edged ellipse, as Cloudinary's `e_vignette[:N]` does with a
  `:strength` of `N / 100`.

  The ellipse is inset by a tenth of the image on each side, and its edge is a
  Gaussian with a sigma of `strength * 50` output pixels, whatever the size of
  the image. A `:strength` of `0.0` cuts the ellipse out with a sharp edge.

  """

  @type t :: %__MODULE__{strength: float()}
  defstruct strength: 0.2
end
