defmodule Image.Plug.Pipeline.EncodedAdjust do
  @moduledoc """
  Applies an `Image.Plug.Pipeline.Operations.Adjust` whose `:method` is
  `:encoded`, the way Cloudflare does.

  The gamma, the brightness and the contrast are sums on the pixel values
  as they are stored, in that order, for a value `v` from 0 to 255:

  * gamma is `255 * (v / 255) ** (1 / gamma)`.

  * brightness is `v * brightness`.

  * contrast is `(v - 127.5) * contrast + 127.5`.

  A result outside 0 to 255 is clipped after the contrast, not between
  the brightness and the contrast. The saturation is last:

  * below `1.0` it mixes the colour, in linear light, with the grey of the
    same luminance. `0.0` is that grey.

  * above `1.0` it raises the saturation `s` of the colour in Okhsl (see
    `Image.Plug.Pipeline.Okhsl`) to `1 - (1 - s) ** (2 * saturation - 1)`,
    which keeps the lightness and the hue and never leaves the gamut. The
    exponent grows no further than `4`, at a saturation of `2.5`. From
    there on, two thirds of the excess over `2.5` is added to the result,
    up to `1.0`.

  The formulas were fitted to the output of the live CDN. A grey stays
  grey here at any saturation, where Cloudflare gives a grey a tint of its
  own rounding errors above `2.5`.

  """

  alias Image.Plug.Pipeline.{Okhsl, Operations}
  alias Vix.Vips.Image, as: Vimage
  alias Vix.Vips.Operation

  # The slopes of Okhsl for every hue, in fine steps because they turn
  # sharply at the primary colours, and its bulge for every hue and
  # lightness above the cusp. Both are read between the steps by interpolation.
  @slope_steps 7200
  @slopes for step <- 0..@slope_steps,
              {below, above, middle_below, middle_above} = Okhsl.slopes(step * 360 / @slope_steps),
              slope <- [below, above, middle_below, middle_above],
              into: <<>>,
              do: <<slope::float-32-native>>

  @share_steps 64
  @hue_steps 360
  @bulges for share <- 0..@share_steps,
              hue <- 0..@hue_steps,
              into: <<>>,
              do: <<Okhsl.bulge(share / @share_steps, hue)::float-32-native>>

  # The slopes of the saturation curve for greys, from black and from white.
  @zero_below 0.4
  @zero_above 0.8

  # A smaller gamma is as black as this one, and its power would overflow.
  @least_gamma 1.0e-3

  # The share of the light in each of the channels of sRGB.
  @luminance [0.2126, 0.7152, 0.0722]

  # Less chroma than any colour that is not grey has in 8 bits.
  @grey_chroma 5.0e-4

  # The saturation that Okhsl gives the middle limit.
  @middle 0.8

  # The strength from which the boost is a sum and no longer a steeper
  # curve, and how much of the excess is added.
  @steepest 2.5
  @excess_share 2 / 3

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
      iex> adjust = %Image.Plug.Pipeline.Operations.Adjust{method: :encoded, brightness: 1.1, contrast: 0.5}
      iex> {:ok, adjusted} = Image.Plug.Pipeline.EncodedAdjust.apply(image, adjust)
      iex> Image.get_pixel(adjusted, 0, 0)
      {:ok, [86, 119, 174]}

  """
  @spec apply(Vimage.t(), Operations.Adjust.t()) :: {:ok, Vimage.t()} | {:error, term()}
  def apply(%Vimage{} = image, %Operations.Adjust{} = adjust) do
    Image.without_alpha_band(image, fn colour ->
      Image.with_colorspace(colour, :srgb, &adjust_bands(&1, adjust))
    end)
  end

  defp adjust_bands(image, adjust) do
    with {:ok, curved} <- gamma(image, adjust.gamma),
         {:ok, toned} <- tone(curved, adjust.brightness, adjust.contrast),
         {:ok, rounded} <- round_to_bytes(toned) do
      saturate(rounded, adjust.saturation)
    end
  end

  defp gamma(image, gamma) when gamma == 1.0 do
    {:ok, image}
  end

  defp gamma(image, gamma) do
    with {:ok, light} <- Operation.linear(image, [1 / 255], [0.0]),
         {:ok, curved} <-
           Operation.math2_const(light, :VIPS_OPERATION_MATH2_POW, [1 / max(gamma, @least_gamma)]) do
      Operation.linear(curved, [255.0], [0.0])
    end
  end

  defp tone(image, brightness, contrast) when brightness == 1.0 and contrast == 1.0 do
    {:ok, image}
  end

  defp tone(image, brightness, contrast) do
    Operation.linear(image, [brightness * contrast], [127.5 * (1 - contrast)])
  end

  # Cloudflare rounds a half down.
  defp round_to_bytes(image) do
    with {:ok, shifted} <- Operation.linear(image, [1.0], [-0.5]),
         {:ok, rounded} <- Operation.round(shifted, :VIPS_OPERATION_ROUND_CEIL),
         {:ok, bytes} <- Operation.cast(rounded, :VIPS_FORMAT_UCHAR) do
      Operation.copy(bytes, interpretation: :VIPS_INTERPRETATION_sRGB)
    end
  end

  defp saturate(image, saturation) when saturation == 1.0 do
    {:ok, image}
  end

  defp saturate(image, saturation) when saturation < 1.0 do
    with {:ok, matrix} <- Vimage.new_matrix_from_array(3, 3, mix_with_grey(saturation)),
         {:ok, light} <- Operation.colourspace(image, :VIPS_INTERPRETATION_scRGB),
         {:ok, mixed} <- Operation.recomb(light, matrix) do
      Operation.colourspace(mixed, :VIPS_INTERPRETATION_sRGB)
    end
  end

  defp saturate(image, saturation) do
    with {:ok, oklab} <- Operation.colourspace(image, :VIPS_INTERPRETATION_OKLAB),
         {:ok, scale} <- chroma_scale(oklab, saturation),
         {:ok, lightness} <- Operation.extract_band(oklab, 0),
         {:ok, chroma} <- Operation.extract_band(oklab, 1, n: 2),
         {:ok, scaled} <- Operation.multiply(chroma, scale),
         {:ok, joined} <- Operation.bandjoin([lightness, scaled]),
         {:ok, joined} <- Operation.copy(joined, interpretation: :VIPS_INTERPRETATION_OKLAB) do
      Operation.colourspace(joined, :VIPS_INTERPRETATION_sRGB)
    end
  end

  defp mix_with_grey(saturation) do
    for row <- 0..2 do
      for {weight, column} <- Enum.with_index(@luminance) do
        if row == column do
          weight * (1 - saturation) + saturation
        else
          weight * (1 - saturation)
        end
      end
    end
  end

  # What to multiply the chroma of each pixel by.
  defp chroma_scale(oklab, saturation) do
    with {:ok, [lightness, a, b]} <- bands(oklab),
         {:ok, hue} <- Operation.math2(b, a, :VIPS_OPERATION_MATH2_ATAN2),
         {:ok, slopes} <- slopes(hue),
         {:ok, bulge} <- bulge(lightness, slopes, hue),
         {:ok, {zero, middle, maximum}} <- limits(lightness, slopes, bulge) do
      low = low_curve(zero, middle)
      high = high_curve(zero, middle, maximum)
      boosted_scale(chroma(a, b), low, high, saturation)
    end
  end

  defp bands(image) do
    last = Vimage.bands(image) - 1

    Enum.reduce_while(last..0//-1, {:ok, []}, fn band, {:ok, bands} ->
      case Operation.extract_band(image, band) do
        {:ok, extracted} -> {:cont, {:ok, [extracted | bands]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp slopes(hue) do
    with {:ok, table} <- table(@slopes, @slope_steps + 1, 1, 4),
         {:ok, column} <- Operation.linear(hue, [@slope_steps / 360], [0.0]),
         {:ok, row} <- Operation.linear(hue, [0.0], [0.0]),
         {:ok, slopes} <- read(table, column, row) do
      bands(slopes)
    end
  end

  # The table stands for the gamut from the cusp to white. A lightness below
  # the cusp reads its first row, where the bulge is 1.
  defp bulge(lightness, [below, above | _middle], hue) do
    with {:ok, table} <- table(@bulges, @hue_steps + 1, @share_steps + 1, 1),
         {:ok, column} <- Operation.linear(hue, [@hue_steps / 360], [0.0]),
         {:ok, row} <-
           Operation.linear(share_to_white(lightness, below, above), [@share_steps * 1.0], [0.0]) do
      read(table, column, row)
    end
  end

  defp share_to_white(lightness, below, above) do
    use Image.Math
    cusp = above / (below + above)
    share = (lightness - cusp) / (1 - cusp)
    (share + abs!(share)) / 2
  end

  defp table(values, width, height, bands) do
    Vimage.new_from_binary(values, width, height, bands, :VIPS_FORMAT_FLOAT)
  end

  defp read(table, column, row) do
    with {:ok, index} <- Operation.bandjoin([column, row]) do
      Operation.mapim(table, index, extend: :VIPS_EXTEND_COPY)
    end
  end

  # The three chromas that the saturation curve of Okhsl goes through: its
  # slope for greys, a saturation of 0.8 and a saturation of 1.
  defp limits(lightness, [below, above, middle_below, middle_above], bulge) do
    use Image.Math
    from_white = 1 - lightness
    zero = soft_minimum(lightness * @zero_below, from_white * @zero_above, 2)
    soft = soft_minimum(lightness * middle_below, from_white * middle_above, 4)
    from_below = lightness * below
    from_above = from_white * above

    with {:ok, triangle} <-
           Operation.ifthenelse(from_below < from_above, from_below, from_above) do
      {:ok, {zero, bulge * soft * 0.9, bulge * triangle}}
    end
  end

  defp soft_minimum(a, b, power) do
    use Image.Math
    (1 / (1 / a ** power + 1 / b ** power)) ** (1 / power)
  end

  defp chroma(a, b) do
    use Image.Math
    (a * a + b * b) ** 0.5
  end

  # The curve of Okhsl from no chroma to the middle limit, and the one from
  # there to the maximum. Each is `x / (slope + bend * x)`, from `start`.
  defp low_curve(zero, middle) do
    use Image.Math
    slope = zero * @middle
    %{start: middle * 0.0, slope: slope, bend: 1 - slope / middle}
  end

  defp high_curve(zero, middle, maximum) do
    use Image.Math
    slope = middle * middle * ((1 - @middle) / (@middle * @middle)) / zero
    %{start: middle, slope: slope, bend: 1 - slope / (maximum - middle)}
  end

  defp boosted_scale(chroma, low, high, strength) do
    use Image.Math

    with {:ok, saturation} <-
           Operation.ifthenelse(
             chroma < high.start,
             along(low, chroma) * @middle,
             along(high, chroma) * (1 - @middle) + @middle
           ),
         saturation = boost(saturation, strength),
         {:ok, boosted} <-
           Operation.ifthenelse(
             saturation < @middle,
             back_along(low, saturation / @middle),
             back_along(high, (saturation - @middle) / (1 - @middle))
           ) do
      # The tables are a little short of the most colourful colours, which
      # are not to lose any of their chroma.
      keeps = chroma < @grey_chroma ||| boosted < chroma
      Operation.ifthenelse(keeps, chroma * 0.0 + 1.0, boosted / chroma)
    end
  end

  defp along(curve, chroma) do
    use Image.Math
    distance = chroma - curve.start
    distance / (curve.slope + curve.bend * distance)
  end

  defp back_along(curve, share) do
    use Image.Math
    curve.start + curve.slope * share / (1 - curve.bend * share)
  end

  defp boost(saturation, strength) do
    exponent = 2 * min(strength, @steepest) - 1
    excess = max(strength - @steepest, 0.0) * @excess_share

    use Image.Math
    at_most_one(1 + excess - (1 - at_most_one(saturation)) ** exponent)
  end

  defp at_most_one(image) do
    use Image.Math
    (image + 1 - abs!(image - 1)) / 2
  end
end
