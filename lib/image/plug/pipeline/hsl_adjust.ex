defmodule Image.Plug.Pipeline.HslAdjust do
  @moduledoc """
  Applies an `Image.Plug.Pipeline.Operations.Adjust` whose `:method` is `:hsl` or
  `:luma`, the way Cloudinary does.

  All four work on the pixel values as they are stored. Cloudinary applies
  one of them to a component; an operation that has several applies them in this
  order:

  * brightness multiplies the lightness `L` of the colour in HSL, and
    saturation its saturation `S`. `0.0` is black for the brightness, and for
    the saturation the grey halfway between the largest and the smallest
    channel.

  * contrast is a sigmoid around the middle, for a value `v` from 0 to 1.
    With `s(v) = 1 / (1 + exp(10 * (contrast - 1) * (0.5 - v)))` it is
    `(s(v) - s(0)) / (s(1) - s(0))` above `1.0`, and the inverse of that
    curve below it. It is at its strongest at `2.0` and at `0.0`.

  * gamma is `v ** (1 / gamma)`, for a gamma of `0.5` to `2.5`.

  With `:luma` the saturation mixes the colour with its luma, which is
  `0.2126 * red + 0.7152 * green + 0.0722 * blue`. `0.0` is that grey, the one
  of `e_grayscale`.

  The formulas were fitted to the output of the live CDN.

  """

  alias Image.Plug.Pipeline.Operations
  alias Vix.Vips.Image, as: Vimage
  alias Vix.Vips.Operation

  # The strengths outside these are the nearest end.
  @least_contrast 0.0
  @most_contrast 2.0
  @least_gamma 0.5
  @most_gamma 2.5

  # The share of each channel in the luma.
  @luma [[0.2126, 0.7152, 0.0722]]

  # How steep the sigmoid is in the middle, at a contrast of 2.0.
  @steepness 10

  @doc """
  Applies the four strengths to an image.

  ### Arguments

  * `image` is a `t:Vix.Vips.Image.t/0`.

  * `adjust` is an `Image.Plug.Pipeline.Operations.Adjust`. A field of `1.0`
    changes nothing.

  ### Returns

  * `{:ok, adjusted_image}`. An alpha band is kept as it is, or

  * `{:error, reason}`.

  ### Example

      iex> image = Image.new!(1, 1, color: [40, 100, 200])
      iex> adjust = %Image.Plug.Pipeline.Operations.Adjust{method: :hsl, contrast: 1.5}
      iex> {:ok, adjusted} = Image.Plug.Pipeline.HslAdjust.apply(image, adjust)
      iex> Image.get_pixel(adjusted, 0, 0)
      {:ok, [23, 88, 219]}

  """
  @spec apply(Vimage.t(), Operations.Adjust.t()) :: {:ok, Vimage.t()} | {:error, term()}
  def apply(%Vimage{} = image, %Operations.Adjust{} = adjust) do
    Image.without_alpha_band(image, fn colour ->
      Image.with_colorspace(colour, :srgb, &adjust_bands(&1, adjust))
    end)
  end

  defp adjust_bands(image, %{method: :luma, saturation: saturation} = adjust)
       when saturation != 1.0 do
    with {:ok, mixed} <- mix_with_luma(image, saturation) do
      adjust_bands(mixed, %{adjust | saturation: 1.0})
    end
  end

  defp adjust_bands(image, adjust) do
    with {:ok, modulated} <- modulate(image, adjust.brightness, adjust.saturation) do
      curve(modulated, adjust.contrast, adjust.gamma)
    end
  end

  defp mix_with_luma(image, saturation) do
    use Image.Math

    with {:ok, matrix} <- Vimage.new_matrix_from_array(3, 1, @luma),
         {:ok, luma} <- Operation.recomb(image, matrix) do
      round_to_bytes((image - luma) * saturation + luma)
    end
  end

  defp modulate(image, brightness, saturation) when brightness == 1.0 and saturation == 1.0 do
    {:ok, image}
  end

  # A channel is its colour's lightness and a part of its chroma, so each is
  # moved to the new lightness and its distance from it scaled as the chroma is.
  defp modulate(image, brightness, saturation) do
    use Image.Math

    with {:ok, lightness} <- lightness(image),
         {:ok, scale} <- chroma_scale(lightness, brightness, saturation) do
      round_to_bytes((image - lightness) * scale + lightness * brightness)
    end
  end

  # From 0 to 255, halfway between the largest and the smallest channel.
  defp lightness(image) do
    with {:ok, red} <- Operation.extract_band(image, 0),
         {:ok, green} <- Operation.extract_band(image, 1),
         {:ok, blue} <- Operation.extract_band(image, 2),
         {:ok, largest} <- Operation.bandrank([red, green, blue], index: 2),
         {:ok, smallest} <- Operation.bandrank([red, green, blue], index: 0),
         {:ok, sum} <- Operation.add(largest, smallest) do
      Operation.linear(sum, [0.5], [0.0])
    end
  end

  defp chroma_scale(lightness, brightness, saturation) when brightness == 1.0 do
    Operation.linear(lightness, [0.0], [saturation / 1])
  end

  # The chroma of a saturation is largest in the middle and none at black and
  # at white. Dividing by none gives 0, and those colours have no chroma to scale.
  defp chroma_scale(lightness, brightness, saturation) do
    with {:ok, brighter} <- Operation.linear(lightness, [brightness / 1], [0.0]),
         {:ok, after_room} <- chroma_room(brighter),
         {:ok, before_room} <- chroma_room(lightness),
         {:ok, scale} <- Operation.divide(after_room, before_room) do
      Operation.linear(scale, [saturation / 1], [0.0])
    end
  end

  defp chroma_room(lightness) do
    with {:ok, from_middle} <- Operation.linear(lightness, [1.0], [-127.5]),
         {:ok, distance} <- Operation.abs(from_middle) do
      Operation.linear(distance, [-1.0], [127.5])
    end
  end

  defp round_to_bytes(image) do
    with {:ok, rounded} <- Operation.round(image, :VIPS_OPERATION_ROUND_RINT),
         {:ok, bytes} <- Operation.cast(rounded, :VIPS_FORMAT_UCHAR) do
      Operation.copy(bytes, interpretation: :VIPS_INTERPRETATION_sRGB)
    end
  end

  defp curve(image, contrast, gamma) when contrast == 1.0 and gamma == 1.0 do
    {:ok, image}
  end

  # One table for all 256 values of a channel.
  defp curve(image, contrast, gamma) do
    steepness = @steepness * (clamp(contrast, @least_contrast, @most_contrast) - 1)
    exponent = 1 / clamp(gamma, @least_gamma, @most_gamma)

    values =
      for byte <- 0..255, into: <<>> do
        contrasted = clamp(sigmoid(byte / 255, steepness), 0.0, 1.0)
        <<round(:math.pow(contrasted, exponent) * 255)>>
      end

    with {:ok, bytes} <- round_to_bytes(image),
         {:ok, table} <- Vimage.new_from_binary(values, 256, 1, 1, :VIPS_FORMAT_UCHAR) do
      Operation.maplut(bytes, table)
    end
  end

  defp sigmoid(value, steepness) when steepness > 0 do
    {least, most} = sigmoid_ends(steepness)
    (logistic(value, steepness) - least) / (most - least)
  end

  defp sigmoid(value, steepness) when steepness < 0 do
    {least, most} = sigmoid_ends(-steepness)
    0.5 + :math.log(1 / (least + value * (most - least)) - 1) / steepness
  end

  defp sigmoid(value, _steepness) do
    value
  end

  defp sigmoid_ends(steepness) do
    {logistic(0.0, steepness), logistic(1.0, steepness)}
  end

  defp logistic(value, steepness) do
    1 / (1 + :math.exp(steepness * (0.5 - value)))
  end

  defp clamp(value, least, most) do
    value
    |> max(least)
    |> min(most)
  end
end
