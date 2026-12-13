defmodule Image.Plug.Pipeline.Operations.Cartoonify do
  @moduledoc """
  Turns the image into a cartoon with `Image.cartoonify/2`: flat regions of
  colour with black outlines.

  `:line_strength` is a number in `0..100` that sets how strong the black
  lines are, and `:color_reduction` is a number in `0..100` that sets how few
  and how bright the colours are, or `:bw` for a grey image. Maps to
  Cloudinary's `e_cartoonify`, whose numbers `Image.cartoonify/2` takes as
  they are.

  """

  @type t :: %__MODULE__{
          line_strength: number(),
          color_reduction: number() | :bw
        }

  defstruct line_strength: 50, color_reduction: 40
end
