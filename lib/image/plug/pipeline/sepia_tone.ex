defmodule Image.Plug.Pipeline.SepiaTone do
  @moduledoc """
  Applies an `Image.Plug.Pipeline.Operations.Sepia` whose `:method` is `:threshold`,
  the way Cloudinary does.

  It is the `-sepia-tone` of ImageMagick, which works on the values of the
  pixels as they are stored. With `i` the luma of a pixel, from 0 to 1, and
  `t` the strength:

  * red is `i + 1 - t`, green `i + 1 - 7t / 6` and blue `i - t / 6`, each
    clipped to the range from 0 to 1. Green and blue are at least `t / 7`.

  * the contrast of the whole image is then stretched, all three channels
    alike. The darkest 0.15% of the pixels become black and the brightest
    0.05% white, measured by the luma of their new colours. Transparent pixels
    count too.

  * last, the HSB brightness `b` of each colour becomes
    `0.5 * b + 0.25 * (sin(pi * (b - 0.5)) + 1)`.

  The tone is brown only for a strength near `0.8`, which is the default of
  Cloudinary. At `1.0` it is a dull red, and a low one is mostly yellow.

  The result was compared with the live CDN at strengths from `-1.0` to
  `10.0`, on photographs, a flat colour and transparent images, and is within
  a level on average.

  """

  alias Vix.Vips.Image, as: Vimage
  alias Vix.Vips.Operation

  # The share of each channel in the luma.
  @luma [0.212656, 0.715158, 0.072186]

  # A luma from 0 to 255 is looked up at this many steps to a level, which
  # makes one more than `@last` entries.
  @steps 32
  @last 255 * @steps

  # The shares of the pixels that become black and white.
  @black 0.0015
  @white 0.0005

  @doc """
  Tones an image.

  ### Arguments

  * `image` is a `t:Vix.Vips.Image.t/0`.

  * `strength` is a number. Cloudinary takes it as a percentage, so its
    `e_sepia:60` is `0.6`.

  ### Returns

  * `{:ok, toned_image}`. An alpha band is kept as it is, and a greyscale
    image becomes a colour image, or

  * `{:error, reason}`.

  ### Example

      iex> image = Image.new!(1, 1, color: [40, 100, 200])
      iex> {:ok, toned} = Image.Plug.Pipeline.SepiaTone.apply(image, 0.8)
      iex> Image.get_pixel(toned, 0, 0)
      {:ok, [150, 115, 63]}

  """
  @spec apply(Vimage.t(), number()) :: {:ok, Vimage.t()} | {:error, term()}
  def apply(%Vimage{} = image, strength) when is_number(strength) do
    with {:ok, image} <- in_color(image) do
      Image.without_alpha_band(image, fn color ->
        Image.with_colorspace(color, :srgb, &tone(&1, strength))
      end)
    end
  end

  defp in_color(image) do
    if Image.colorspace(image) in [:bw, :grey16] do
      Image.to_colorspace(image, :srgb)
    else
      {:ok, image}
    end
  end

  # Every step is a function of the luma, once the stretch is known from how
  # many pixels have each, so one table holds them all.
  defp tone(image, strength) do
    with {:ok, matrix} <- Vimage.new_matrix_from_array(3, 1, [@luma]),
         {:ok, luma} <- Operation.recomb(image, matrix),
         {:ok, scaled} <- Operation.linear(luma, [@steps / 1], [0.0]),
         {:ok, rounded} <- Operation.round(scaled, :VIPS_OPERATION_ROUND_RINT),
         {:ok, index} <- Operation.cast(rounded, :VIPS_FORMAT_USHORT),
         {:ok, histogram} <- Operation.hist_find(index),
         {:ok, counts} <- counts(histogram),
         {:ok, table} <- table(counts, strength),
         {:ok, toned} <- Operation.maplut(index, table) do
      Operation.copy(toned, interpretation: :VIPS_INTERPRETATION_sRGB)
    end
  end

  # How many pixels have each luma, up to the largest there is.
  defp counts(histogram) do
    with {:ok, binary} <- Vimage.write_to_binary(histogram) do
      {:ok, for(<<count::native-unsigned-32 <- binary>>, do: count)}
    end
  end

  defp table(counts, strength) do
    tones = Enum.map(0..@last, &tone_of(&1 / @last, strength))
    ends = stretch_ends(counts, tones)

    table =
      for tone <- tones, into: <<>> do
        tone
        |> stretch(ends)
        |> deepen()
        |> to_bytes()
      end

    Vimage.new_from_binary(table, @last + 1, 1, 3, :VIPS_FORMAT_UCHAR)
  end

  defp tone_of(luma, strength) do
    least = clip(strength / 7)

    {
      clip(luma + 1 - strength),
      max(clip(luma + 1 - 7 * strength / 6), least),
      max(clip(luma - strength / 6), least)
    }
  end

  # A brighter pixel never has a darker tone, so the tones are in order too.
  defp stretch_ends(counts, tones) do
    pixels = Enum.sum(counts)
    counted = Enum.zip(counts, tones)

    darkest = first_past(counted, pixels * @black)

    brightest =
      counted
      |> Enum.reverse()
      |> first_past(pixels * @white)

    {darkest, brightest}
  end

  # The luma of the first tone with more than `limit` pixels up to it.
  defp first_past(counted, limit) do
    {_pixels, tone} =
      Enum.reduce_while(counted, {0, {0.0, 0.0, 0.0}}, fn {count, tone}, {pixels, _tone} ->
        past(pixels + count, tone, limit)
      end)

    luma(tone)
  end

  defp past(pixels, tone, limit) when pixels > limit do
    {:halt, {pixels, tone}}
  end

  defp past(pixels, tone, _limit) do
    {:cont, {pixels, tone}}
  end

  defp luma({red, green, blue}) do
    [red_share, green_share, blue_share] = @luma
    red * red_share + green * green_share + blue * blue_share
  end

  # An image of one tone has nothing to stretch.
  defp stretch(tone, {same, same}) do
    tone
  end

  defp stretch({red, green, blue}, {darkest, brightest}) do
    range = brightest - darkest

    {
      clip((red - darkest) / range),
      clip((green - darkest) / range),
      clip((blue - darkest) / range)
    }
  end

  # The brightness of HSB is the largest channel.
  defp deepen({red, green, blue} = tone) do
    brightness = Enum.max([red, green, blue])

    if brightness > 0 do
      deeper = 0.5 * brightness + 0.25 * (:math.sin(:math.pi() * (brightness - 0.5)) + 1)
      scale = deeper / brightness
      {red * scale, green * scale, blue * scale}
    else
      tone
    end
  end

  defp to_bytes({red, green, blue}) do
    <<round(red * 255), round(green * 255), round(blue * 255)>>
  end

  defp clip(value) do
    value
    |> max(0.0)
    |> min(1.0)
  end
end
