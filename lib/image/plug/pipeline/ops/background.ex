defmodule Image.Plug.Pipeline.Ops.Background do
  @moduledoc """
  Background fill operation. Flattens any transparency in the working
  image against the given solid colour.

  The colour is parsed lazily by the interpreter — accepted forms are
  `#rgb`, `#rrggbb`, `#rrggbbaa`, CSS colour names, and `rgb()` /
  `rgba()` functional notation.

  * `:order` is when the colour is filled in: `:before_effects`, or `:last`,
    behind everything the other operations left transparent, such as rounded
    corners and a translucent border.

  """

  @type t :: %__MODULE__{color: String.t(), order: :before_effects | :last}

  @enforce_keys [:color]
  defstruct [:color, order: :before_effects]
end
