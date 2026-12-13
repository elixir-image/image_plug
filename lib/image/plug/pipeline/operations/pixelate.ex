defmodule Image.Plug.Pipeline.Operations.Pixelate do
  @moduledoc """
  Block-style pixelation.

  `:scale` is the scale factor passed to `Image.pixelate/2`. Smaller
  values produce coarser blocks: `1 / n` gives blocks of about `n`
  pixels, and `1` or more leaves the image as it is.

  `{:auto, ratio}` sizes the blocks from the image instead, as
  Cloudinary does for an `e_pixelate` without a value: a tenth of the
  square root of the image's area, and at least 10 pixels, times
  `ratio`.

  `:method` is `:average`, where `Image.pixelate/2` fills the image with
  blocks of equal size, each the average of its pixels, as Cloudinary does,
  or `:center`, where the blocks are exactly `1 / scale` pixels from the top
  left, the last ones cut off at the right and bottom, and each takes the
  colour sampled at the centre of its full size, kept within the image, as
  imgix does.

  """

  @smallest_auto_block 10

  @type scale :: number() | {:auto, ratio :: number()}

  @type t :: %__MODULE__{scale: scale(), method: :average | :center}
  defstruct scale: 0.05, method: :average

  @doc """
  Returns the scale factor for an image of the given size.

  ### Arguments

  * `scale` is a `t:scale/0`.

  * `width` and `height` are the size of the image, or of the part of it
    that is pixelated, in pixels.

  ### Returns

  * a number to give to `Image.pixelate/2`.

  ### Examples

      iex> Image.Plug.Pipeline.Operations.Pixelate.scale_for(0.05, 600, 400)
      0.05

      iex> Image.Plug.Pipeline.Operations.Pixelate.scale_for({:auto, 1}, 1000, 1000)
      0.01

      iex> Image.Plug.Pipeline.Operations.Pixelate.scale_for({:auto, 1}, 64, 64)
      0.1

  """
  @spec scale_for(scale(), pos_integer(), pos_integer()) :: number()
  def scale_for({:auto, ratio}, width, height) do
    block = max(:math.sqrt(width * height) / 10, @smallest_auto_block)
    1 / (block * ratio)
  end

  def scale_for(scale, _width, _height) when is_number(scale) do
    scale
  end
end
