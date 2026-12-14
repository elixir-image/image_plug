defmodule Image.Plug.Pipeline.ProminentColor do
  @moduledoc """
  Picks the colour that Cloudinary's `e_replace_color` replaces when the URL
  does not name one.

  `pick/1` finds the place in Lab with the heaviest pixels within a distance of
  16, and returns their mean. A pixel weighs 1, or 3 from an HSV saturation of
  0.25, or 5 from 0.75, so a colourful object wins from a larger plain
  background. One that is nearly black weighs a quarter of that, and a fully
  transparent one nothing.

  The weights of the saturation were measured on the live CDN with images of
  two colours. The rest is an approximation, as the CDN does not document how it
  picks. On 23 photos the colour was 6 from that of the live CDN in Lab on
  average, within 10 on 19 of them, and 27 at worst.

  """

  alias Vix.Vips.Image, as: Vimage
  alias Vix.Vips.Operation

  # How near in Lab the pixels of one colour are.
  @radius 16

  # Pixels are counted in cubes of this size in Lab, and the heaviest of them
  # are tried as the centre.
  @cube 4
  @candidates 60

  # How often the mean of the pixels around the centre becomes the next centre.
  @rounds 3

  # A larger image is read at about this many points of a grid.
  @sample_size 40_000

  @some_saturation 0.25
  @high_saturation 0.75

  # A colour this dark and this near to grey is nearly black.
  @dark_lightness 16
  @dark_chroma 8
  @dark_weight 0.25

  @doc """
  Returns the most prominent colour of an image.

  ### Arguments

  * `image` is a `t:Vix.Vips.Image.t/0`.

  ### Returns

  * `{:ok, [l, a, b]}`, the colour in Lab, or

  * `:none` when every pixel is transparent, or

  * `{:error, reason}`.

  ### Example

      iex> image = Image.new!(10, 10, color: [200, 50, 20])
      iex> {:ok, color} = Image.Plug.Pipeline.ProminentColor.pick(image)
      iex> Enum.map_join(color, ", ", &round/1)
      "45, 57, 51"

  """
  @spec pick(Vimage.t()) :: {:ok, [float()]} | :none | {:error, term()}
  def pick(%Vimage{} = image) do
    with {:ok, sample} <- sample(image),
         {:ok, rgb, opacity} <- rgb_and_opacity(sample),
         {:ok, lab} <- Operation.colourspace(rgb, :VIPS_INTERPRETATION_LAB),
         {:ok, rgb} <- Vimage.write_to_binary(rgb),
         {:ok, lab} <- Vimage.write_to_binary(lab),
         {:ok, opacity} <- Vimage.write_to_binary(opacity) do
      rgb
      |> cubes(lab, opacity, %{})
      |> Map.values()
      |> Enum.map(&centre/1)
      |> heaviest()
    end
  end

  # The points of the grid are pixels of the image. An average of several would
  # be a colour that is not in it.
  defp sample(image) do
    pixels = Image.width(image) * Image.height(image)
    step = max(1, floor(:math.sqrt(pixels / @sample_size)))
    across = min(step, Image.width(image))
    down = min(step, Image.height(image))

    with {:ok, sample} <- Operation.subsample(image, across, down) do
      Vimage.copy_memory(sample)
    end
  end

  defp rgb_and_opacity(sample) do
    {colors, alpha} = Image.split_alpha(sample)

    with {:ok, rgb} <- Operation.colourspace(colors, :VIPS_INTERPRETATION_sRGB),
         {:ok, opacity} <- opacity(alpha, sample) do
      {:ok, rgb, opacity}
    end
  end

  # One byte to a pixel, 0 where it is fully transparent.
  defp opacity(nil, sample) do
    with {:ok, black} <- Operation.black(Image.width(sample), Image.height(sample)) do
      Operation.linear(black, [0.0], [255.0], uchar: true)
    end
  end

  defp opacity(alpha, _sample) do
    Operation.relational_const(alpha, :VIPS_OPERATION_RELATIONAL_MORE, [0.0])
  end

  defp cubes(
         <<_rgb::binary-3, rgb::binary>>,
         <<_lab::binary-12, lab::binary>>,
         <<0, opacity::binary>>,
         cubes
       ) do
    cubes(rgb, lab, opacity, cubes)
  end

  defp cubes(
         <<red, green, blue, rgb::binary>>,
         <<l::float-32-native, a::float-32-native, b::float-32-native, lab::binary>>,
         <<_opaque, opacity::binary>>,
         cubes
       ) do
    key = {round(l / @cube), round(a / @cube), round(b / @cube)}
    weight = saturation_weight(red, green, blue) * darkness_weight(l, a, b)

    cubes =
      Map.update(cubes, key, {weight, 1, l, a, b}, fn {total, count, ls, as, bs} ->
        {total + weight, count + 1, ls + l, as + a, bs + b}
      end)

    cubes(rgb, lab, opacity, cubes)
  end

  defp cubes(<<>>, <<>>, <<>>, cubes) do
    cubes
  end

  defp saturation_weight(red, green, blue) do
    largest = max(red, max(green, blue))
    range = largest - min(red, min(green, blue))

    cond do
      largest > 0 and range >= @high_saturation * largest -> 5
      largest > 0 and range >= @some_saturation * largest -> 3
      true -> 1
    end
  end

  defp darkness_weight(l, a, b)
       when l < @dark_lightness and a * a + b * b < @dark_chroma * @dark_chroma do
    @dark_weight
  end

  defp darkness_weight(_l, _a, _b) do
    1
  end

  defp centre({weight, count, l, a, b}) do
    {weight, count, {l / count, a / count, b / count}}
  end

  defp heaviest([]) do
    :none
  end

  defp heaviest(cubes) do
    {_weight, _count, start} =
      cubes
      |> Enum.sort(:desc)
      |> Enum.take(@candidates)
      |> Enum.max_by(fn {_weight, _count, point} -> weight_near(cubes, point) end)

    {l, a, b} = Enum.reduce(1..@rounds, start, fn _round, point -> mean_near(cubes, point) end)
    {:ok, [l, a, b]}
  end

  defp weight_near(cubes, point) do
    cubes
    |> Enum.filter(&near?(&1, point))
    |> Enum.reduce(0, fn {weight, _count, _point}, sum -> sum + weight end)
  end

  defp mean_near(cubes, point) do
    cubes
    |> Enum.filter(&near?(&1, point))
    |> mean(point)
  end

  defp mean([], point) do
    point
  end

  defp mean(cubes, _point) do
    {count, l, a, b} =
      Enum.reduce(cubes, {0, 0.0, 0.0, 0.0}, fn {_weight, count, {l, a, b}},
                                                {counts, ls, as, bs} ->
        {counts + count, ls + count * l, as + count * a, bs + count * b}
      end)

    {l / count, a / count, b / count}
  end

  defp near?({_weight, _count, {l, a, b}}, {l0, a0, b0}) do
    (l - l0) * (l - l0) + (a - a0) * (a - a0) + (b - b0) * (b - b0) < @radius * @radius
  end
end
