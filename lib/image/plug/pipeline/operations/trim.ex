defmodule Image.Plug.Pipeline.Operations.Trim do
  @moduledoc """
  Trim operation. Removes border pixels from the working image.

  Two modes:

  * `:border` — trim the edges that match a border colour: the
    `:color` field as an `[r, g, b]` list in `0..255`, or by default the
    colour of the top-left pixel. An edge pixel is border when no band
    differs from that colour by more than `:threshold` (`0..255`).

  * `:explicit` — trim a fixed number of pixels from each edge given by
    the `:top`, `:right`, `:bottom`, `:left` fields.

  """

  @type mode :: :border | :explicit
  @type t :: %__MODULE__{
          mode: mode(),
          color: nil | [0..255],
          threshold: non_neg_integer(),
          top: non_neg_integer(),
          right: non_neg_integer(),
          bottom: non_neg_integer(),
          left: non_neg_integer()
        }

  defstruct mode: :border,
            color: nil,
            threshold: 10,
            top: 0,
            right: 0,
            bottom: 0,
            left: 0
end
