defmodule Image.Plug.Pipeline.Operations.Equalize do
  @moduledoc """
  Stretches the lightness of an image to the full range. Maps to
  ImageKit's `e-contrast`.

  The lightness that 1% of the pixels are darker than becomes black, and the
  one that 1% are lighter than becomes white. The colours keep their hue, and
  transparency is not changed. See `Image.equalize/2` with `:luminance`.

  It has no fields.

  """

  @type t :: %__MODULE__{}
  defstruct []
end
