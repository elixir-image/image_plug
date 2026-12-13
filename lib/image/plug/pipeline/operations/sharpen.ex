defmodule Image.Plug.Pipeline.Operations.Sharpen do
  @moduledoc """
  Edge-enhancement operation. `:method` is how the image is sharpened.

  * `:lightness` sharpens the lightness of the image with `Image.sharpen/2`,
    by `:sigma`, `:flat_amount` and `:jagged_amount`. A `:sigma` of `0.0`
    is no sharpening. This is the default.

  * `:unsharp_mask` adds `:amount` times the difference between a pixel and
    the average of its neighbours, with `Image.unsharp_mask/2`. An `:amount`
    of `0.0` is no sharpening, and a negative one blurs. The other fields it
    uses are:

    * `:average` is `:gaussian`, weighed by `:sigma`, or `:box`, where all
      neighbours count the same.

    * `:radius` is how many pixels on each side are averaged, or `nil` for
      all that count.

    * `:threshold` is the smallest difference that is sharpened, from
      `0.0` to `1.0`, the full range.

    * `:light` is `:encoded`, to sharpen the pixel values as they are
      stored, or `:linear`, to sharpen the light they stand for.

    * `:alpha` is `:sharpen`, to sharpen the opacity of a transparent image
      with its colours, or `:keep`, to leave it as it is.

  """

  @type t :: %__MODULE__{
          method: :lightness | :unsharp_mask,
          sigma: float(),
          flat_amount: float(),
          jagged_amount: float(),
          average: :gaussian | :box,
          radius: pos_integer() | nil,
          amount: float(),
          threshold: float(),
          light: :encoded | :linear,
          alpha: :sharpen | :keep
        }

  defstruct method: :lightness,
            sigma: 0.0,
            flat_amount: 0.0,
            jagged_amount: 3.0,
            average: :gaussian,
            radius: nil,
            amount: 1.0,
            threshold: 0.0,
            light: :encoded,
            alpha: :sharpen
end
