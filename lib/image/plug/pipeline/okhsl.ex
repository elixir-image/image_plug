defmodule Image.Plug.Pipeline.Okhsl do
  @moduledoc """
  The chroma limits that define a saturation in
  [Okhsl](https://bottosson.github.io/posts/colorpicker/), Björn
  Ottosson's colour space for picking colours.

  Okhsl measures the saturation of a colour against the most chroma that
  sRGB can show at the same OKLab lightness and hue. For one hue those
  chromas make a triangle, from black and from white to the cusp, the most
  colourful sRGB colour of the hue, whose upper side bulges a little.
  `slopes/1` gives the sides of the triangle and `bulge/2` how far the
  gamut is from it, as in the reference implementation in Ottosson's
  `ok_color.h`. `Image.Plug.Pipeline.EncodedAdjust` keeps both in tables.

  """

  # Steps of bisection, enough for the precision of a 32-bit float.
  @bisections 26

  # More chroma than any sRGB colour has.
  @chroma_ceiling 0.4

  # The cusp is looked for in these steps, from more chroma for each unit of
  # lightness than any sRGB colour has.
  @saturation_steps 300
  @saturation_step 0.005

  # The lightness is kept this far from white, where no chroma is possible.
  @white_margin 1.0e-3

  # How far below zero a channel may be, in linear light, for a colour on
  # the edge of the gamut.
  @tolerance 1.0e-3

  @doc """
  Returns the slopes that limit the chroma for a hue.

  ### Arguments

  * `hue` is an OKLab hue in degrees.

  ### Returns

  * `{below, above, middle_below, middle_above}`. The first two are the
    chroma of the cusp for each unit of lightness from black, and from
    white. The last two are the slopes of the same sides for the chroma of
    a saturation of `0.8`, smoothed over the hues.

  ### Example

      iex> slopes = Image.Plug.Pipeline.Okhsl.slopes(29.2)
      iex> slopes
      ...>   |> Tuple.to_list()
      ...>   |> Enum.map(&Float.round(&1, 2))
      [0.41, 0.69, 0.33, 0.67]

  """
  @spec slopes(number()) :: {float(), float(), float(), float()}
  def slopes(hue) when is_number(hue) do
    direction = direction(hue)
    {lightness, chroma} = cusp(direction)
    {middle_below, middle_above} = middle_slopes(direction)
    {chroma / lightness, chroma / (1 - lightness), middle_below, middle_above}
  end

  @doc """
  Returns the most chroma sRGB can show for a hue, as a multiple of the
  chroma on the triangle of `slopes/1`, for a lightness above the cusp.
  Below the cusp the gamut is the triangle.

  ### Arguments

  * `share` is how far the lightness is on the way from the cusp to white,
    from `0.0` to `1.0`.

  * `hue` is an OKLab hue in degrees.

  ### Returns

  * a float, `1.0` at the cusp.

  ### Example

      iex> Image.Plug.Pipeline.Okhsl.bulge(0.5, 29.2)
      ...>   |> Float.round(2)
      0.82

  """
  @spec bulge(number(), number()) :: float()
  def bulge(share, hue) when is_number(share) and is_number(hue) do
    share = min(share, 1 - @white_margin)

    if share <= 0 do
      1.0
    else
      direction = direction(hue)
      {cusp_lightness, cusp_chroma} = cusp(direction)
      lightness = cusp_lightness + share * (1 - cusp_lightness)
      chroma = maximum_chroma(lightness, direction, 0.0, @chroma_ceiling, @bisections)
      chroma / ((1 - share) * cusp_chroma)
    end
  end

  defp direction(hue) do
    radians = hue * :math.pi() / 180
    {:math.cos(radians), :math.sin(radians)}
  end

  # The most colourful sRGB colour of a hue.
  defp cusp(direction) do
    {a, b} = direction
    saturation = maximum_saturation(direction)
    {red, green, blue} = linear_rgb(1.0, saturation * a, saturation * b)
    lightness = :math.pow(1 / Enum.max([red, green, blue]), 1 / 3)
    {lightness, lightness * saturation}
  end

  # The most chroma for each unit of lightness that is in the gamut, found
  # from above, so that the far side of the hollow beside pure blue counts.
  defp maximum_saturation(direction) do
    step = Enum.find(@saturation_steps..0//-1, &in_gamut?(direction, &1 * @saturation_step))
    low = step * @saturation_step
    maximum_saturation(direction, low, low + @saturation_step, @bisections)
  end

  defp maximum_saturation(_direction, low, _high, 0) do
    low
  end

  defp maximum_saturation(direction, low, high, steps) do
    saturation = (low + high) / 2

    if in_gamut?(direction, saturation) do
      maximum_saturation(direction, saturation, high, steps - 1)
    else
      maximum_saturation(direction, low, saturation, steps - 1)
    end
  end

  defp in_gamut?({a, b}, saturation) do
    {red, green, blue} = linear_rgb(1.0, saturation * a, saturation * b)
    Enum.min([red, green, blue]) >= -@tolerance
  end

  defp maximum_chroma(_lightness, _direction, low, _high, 0) do
    low
  end

  defp maximum_chroma(lightness, {a, b} = direction, low, high, steps) do
    chroma = (low + high) / 2
    {red, green, blue} = linear_rgb(lightness, chroma * a, chroma * b)

    if Enum.min([red, green, blue]) >= -@tolerance and Enum.max([red, green, blue]) <= 1.0 do
      maximum_chroma(lightness, direction, chroma, high, steps - 1)
    else
      maximum_chroma(lightness, direction, low, chroma, steps - 1)
    end
  end

  # Ottosson's polynomials for a smooth version of the cusp's two slopes.
  defp middle_slopes({a, b}) do
    below =
      0.11516993 +
        1 /
          (7.44778970 + 4.15901240 * b +
             a *
               (-2.19557347 + 1.75198401 * b +
                  a *
                    (-2.13704948 - 10.02301043 * b +
                       a * (-4.24894561 + 5.38770819 * b + 4.69891013 * a))))

    above =
      0.11239642 +
        1 /
          (1.61320320 - 0.68124379 * b +
             a *
               (0.40370612 + 0.90148123 * b +
                  a *
                    (-0.27087943 + 0.61223990 * b +
                       a * (0.00299215 - 0.45399568 * b - 0.14661872 * a))))

    {below, above}
  end

  defp linear_rgb(lightness, a, b) do
    long = cube(lightness + 0.3963377774 * a + 0.2158037573 * b)
    medium = cube(lightness - 0.1055613458 * a - 0.0638541728 * b)
    short = cube(lightness - 0.0894841775 * a - 1.2914855480 * b)

    {4.0767416621 * long - 3.3077115913 * medium + 0.2309699292 * short,
     -1.2684380046 * long + 2.6097574011 * medium - 0.3413193965 * short,
     -0.0041960863 * long - 0.7034186147 * medium + 1.7076147010 * short}
  end

  defp cube(value) do
    value * value * value
  end
end
