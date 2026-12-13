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

  * `:gamut` is `nil`, or `:display_p3` for a colour that, on an image with a
    colour profile of its own, is written in that profile less what it has
    below zero in Display P3, as imgix draws it. The saturated green of Adobe
    RGB comes out as the green of Display P3.

  A `:color` with transparency keeps it outside the image, and inside it lets
  the image show through.

  An `:inside` border without a `:radius` may also have widths that are a
  fraction of a pixel, the pixel at its inner edge covered in proportion and
  blended as light, or `{:relative, fraction}` of the image's shorter side,
  as imgix draws them.

  """

  @typedoc """
  The width of one side: whole pixels, or for an `:inside` border without a
  `:radius` a fraction of a pixel or of the image's shorter side.

  """
  @type width :: non_neg_integer() | float() | {:relative, float()}

  @type t :: %__MODULE__{
          color: String.t(),
          top: width(),
          right: width(),
          bottom: width(),
          left: width(),
          placement: :outside | :inside,
          order: :before_effects | :after_effects | :last,
          radius: nil | pos_integer() | :max,
          background: nil | Image.Plug.Pipeline.Operations.Background.t(),
          gamut: nil | :display_p3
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
            radius: nil,
            gamut: nil

  @doc """
  Scales the widths of a border, for a delivery at a higher pixel density.

  ### Arguments

  * `border` is a `t:t/0`.

  * `scale` is the number of output pixels for each pixel of the widths.

  ### Returns

  * The `t:t/0` with its four widths scaled, a fraction of a pixel kept and a
    relative width left as it is.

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
      | top: scale_width(border.top, scale),
        right: scale_width(border.right, scale),
        bottom: scale_width(border.bottom, scale),
        left: scale_width(border.left, scale)
    }
  end

  defp scale_width({:relative, _fraction} = width, _scale) do
    width
  end

  defp scale_width(width, scale) do
    width * scale
  end
end
