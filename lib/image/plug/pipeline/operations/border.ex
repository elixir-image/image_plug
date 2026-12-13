defmodule Image.Plug.Pipeline.Operations.Border do
  @moduledoc """
  Border operation. Adds a coloured border of the given per-side widths,
  in output pixels.

  * `:placement` is `:outside`, where the border is added around the image,
    which grows by it, or `:inside`, where it covers the edges of the image,
    which keeps its size.

  * `:order` is when the border is drawn: `:before_effects`, so that colour
    adjustments, blur and the other effects change it too, `:after_effects`,
    where only overlays and masks come later, or `:last`.

  * `:radius` is the corner radius of the image that an `:outside` border
    follows, as in `Image.Plug.Pipeline.Operations.Rounded`, or `nil` for a square
    one.

  * `:background` is an `Image.Plug.Pipeline.Operations.Background` the
    bordered image is laid over, or `nil` for none.
    Cloudinary draws `bo_` on a canvas of `b_`, so a translucent `b_` shows
    once under the border and twice under the image, with the final `b_`.

  A `:color` with transparency keeps it outside the image, and inside it lets
  the image show through.

  """

  @type t :: %__MODULE__{
          color: String.t(),
          top: non_neg_integer(),
          right: non_neg_integer(),
          bottom: non_neg_integer(),
          left: non_neg_integer(),
          placement: :outside | :inside,
          order: :before_effects | :after_effects | :last,
          radius: nil | pos_integer() | :max,
          background: nil | Image.Plug.Pipeline.Operations.Background.t()
        }

  @enforce_keys [:color]
  defstruct color: "#000000",
            top: 0,
            right: 0,
            bottom: 0,
            left: 0,
            placement: :outside,
            background: nil,
            order: :before_effects,
            radius: nil

  @doc """
  Scales the widths of a border, for a delivery at a higher pixel density.

  ### Arguments

  * `border` is a `t:t/0`.

  * `scale` is the number of output pixels for each pixel of the widths.

  ### Returns

  * The `t:t/0` with its four widths scaled.

  ### Example

      iex> border = %Image.Plug.Pipeline.Operations.Border{color: "#000000", top: 4, left: 1}
      iex> scaled = Image.Plug.Pipeline.Operations.Border.scale(border, 2)
      iex> {scaled.top, scaled.right, scaled.left}
      {8, 0, 2}

  """
  @spec scale(t(), number()) :: t()
  def scale(%__MODULE__{} = border, scale) when is_number(scale) and scale > 0 do
    %{
      border
      | top: round(border.top * scale),
        right: round(border.right * scale),
        bottom: round(border.bottom * scale),
        left: round(border.left * scale)
    }
  end
end
