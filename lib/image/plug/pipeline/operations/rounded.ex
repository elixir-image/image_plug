defmodule Image.Plug.Pipeline.Operations.Rounded do
  @moduledoc """
  Rounded-corners mask operation. `:radius` is the corner
  radius in pixels, at most half the shorter side. The atom
  `:max` cuts out the ellipse that fills the image, a circle
  for a square one. Maps to Cloudinary's `r_<n>` and `r_max`.

  With `circle: true`, a radius of more than half the shorter side, or
  `:max`, cuts the image to the square at its centre and makes a circle of
  it. Maps to ImageKit's `r-<n>` and `r-max`.

  """

  @type t :: %__MODULE__{radius: pos_integer() | :max, circle: boolean()}
  defstruct radius: 50, circle: false
end
