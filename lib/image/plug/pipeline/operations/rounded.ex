defmodule Image.Plug.Pipeline.Operations.Rounded do
  @moduledoc """
  Rounded-corners mask operation. `:radius` is the corner
  radius in pixels, at most half the shorter side. The atom
  `:max` cuts out the ellipse that fills the image, a circle
  for a square one. Maps to Cloudinary's `r_<n>` and `r_max`.

  With `circle: true`, a radius of more than half the longer side, or
  `:max`, cuts the image to the square at its centre and makes a circle of
  it. A smaller radius makes elliptical corners once it is more than half
  the shorter side: each of the corner's radii is reduced to half its own
  side. Maps to ImageKit's `r-<n>` and `r-max`.

  `:cut` is `nil`, or how ImageKit cuts a bordered image before it rounds
  it: back to the size the URL asked for, from the top-left corner, so the
  border is cut off on the right or below. `:border` is the width of the
  border on each side, and `:sides` the sides the URL set, `:width`,
  `:height` or `:both`. A side the URL did not set keeps the aspect ratio of
  the bordered image, rounded down.

  """

  @type cut :: %{border: non_neg_integer(), sides: :width | :height | :both}

  @type t :: %__MODULE__{
          radius: pos_integer() | :max,
          circle: boolean(),
          cut: nil | cut()
        }

  defstruct radius: 50, circle: false, cut: nil
end
