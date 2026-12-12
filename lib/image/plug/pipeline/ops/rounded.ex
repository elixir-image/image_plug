defmodule Image.Plug.Pipeline.Ops.Rounded do
  @moduledoc """
  Rounded-corners mask operation. `:radius` is the corner
  radius in pixels, at most half the shorter side. The atom
  `:max` cuts out the ellipse that fills the image, a circle
  for a square one. Maps to Cloudinary's `r_<n>` and `r_max`.

  """

  @type t :: %__MODULE__{radius: pos_integer() | :max}
  defstruct radius: 50
end
