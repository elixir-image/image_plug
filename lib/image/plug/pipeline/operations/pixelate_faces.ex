defmodule Image.Plug.Pipeline.Operations.PixelateFaces do
  @moduledoc """
  Pixelates only the regions of an image occupied by detected
  faces, leaving the rest of the image untouched. Maps to
  Cloudinary's `e_pixelate_faces[:N]`.

  `:scale` is that of `Image.Plug.Pipeline.Operations.Pixelate`, and
  `{:auto, ratio}` sizes the blocks of each face from its own box. The
  interpreter
  delegates to `Image.Plug.FaceAware.pixelate_faces/2`, which
  is gated on the optional `:image_vision` dependency.

  """

  @type t :: %__MODULE__{scale: Image.Plug.Pipeline.Operations.Pixelate.scale()}
  defstruct scale: 0.05
end
