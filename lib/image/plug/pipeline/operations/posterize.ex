defmodule Image.Plug.Pipeline.Operations.Posterize do
  @moduledoc """
  Tonal-quantisation operation with `Image.posterize/2`. `:levels`
  in `2..256` is the number of distinct values per band. No provider
  parser produces it: Cloudinary's `e_cartoonify` is
  `Image.Plug.Pipeline.Operations.Cartoonify`.

  """

  @type t :: %__MODULE__{levels: pos_integer()}
  defstruct levels: 5
end
