defmodule Image.Plug.Pipeline.DisplayP3Adjust do
  @moduledoc """
  Applies an `Image.Plug.Pipeline.Operations.Adjust` whose `:method` is
  `:display_p3`, the way imgix does. The normaliser moves the
  `Image.Plug.Pipeline.Operations.Tint` and `Image.Plug.Pipeline.Operations.Sepia` of imgix
  into its `:tint` and `:sepia`, so all the tones run in one pass.

  imgix converts the image to the Display P3 colour space, works on a value
  `v` from 0 to 1 of each channel, and converts the result back. The four
  strengths apply in this order, whatever their order in the URL:

  * gamma raises `v`, as light, to the power `3 ** log2(gamma)`. A gamma
    above `1.0` is therefore darker and `2.0` is the cube. `0.0` is white,
    except for black, and anything below it is black.

  * a tint lays its colour `c` over the luminance `l`, which is
    `0.2126 R + 0.7152 G + 0.0722 B` of the light. The result is `2 * l * c`
    up to the middle and `1 - 2 * (1 - l) * (1 - c)` above it, as light, and is
    mixed with the image by the strength. The colour is read in the generic RGB
    of Apple, which has a gamma of 1.8 and primaries of its own, so pure red
    comes out with some green.

  * saturation is `grey + (v - grey) * saturation`, where `v` is the value
    as it is stored and the grey is `0.2126 R + 0.7152 G + 0.0722 B` of the
    stored values.

  * contrast is `(v - 0.5) * contrast + 0.5` on the stored value, with
    `127 / 255` in place of `0.5` for a contrast below `1.0`.

  * brightness is `v + brightness - 1`, after the contrast is clipped to the
    range of `v`.

  A strength below `0.0` carries on along the same line: it turns the colours
  or the tones around.

  Sepia comes after all of them. It is a colour that depends only on the
  luminance `l` of the light: each channel is a polynomial of `l ** (1 / 2.2)`,
  raised to the power 2.2. It is mixed with the image by the strength, as light.

  The formulas were fitted to the output of the live CDN.

  """

  alias Image.ICCProfile
  alias Image.Plug.Pipeline.Operations
  alias Vix.Vips.Image, as: Vimage
  alias Vix.Vips.Operation

  # The light of Display P3 from that of sRGB, and back. Both have the white
  # point D65.
  @from_srgb [
    [0.8224619687, 0.1775380313, 0.0],
    [0.0331941989, 0.9668058011, 0.0],
    [0.0170826307, 0.0723974407, 0.9105199286]
  ]
  @to_srgb [
    [1.2249401763, -0.2249401763, 0.0],
    [-0.0420569547, 1.0420569547, 0.0],
    [-0.0196375546, -0.0786360456, 1.0982736001]
  ]

  # The light of Display P3 from that of Apple's generic RGB, and the gamma of
  # the latter.
  @from_generic [
    [0.8461782, 0.1459549, 0.007867],
    [0.0540477, 0.9163659, 0.0295865],
    [0.0171438, 0.0665359, 0.9163203]
  ]
  @generic_gamma 1.8

  # The share of each channel in the grey, and in the luminance.
  @grey [0.2126, 0.7152, 0.0722]

  # The sepia of each channel, from the constant to the highest power.
  @sepia [
    [0.0096, 1.7699, -2.7362, 4.6792, -4.1395, 1.4195],
    [-0.0299, 1.1892, -1.2223, 2.6614, -2.3801, 0.7771],
    [0.0095, 0.006, 1.003, -0.0556, 0.0, 0.0]
  ]
  @sepia_gamma 2.2

  # The largest value of 16 bits, which hold the stored values and look up the
  # sepia.
  @white 65_535

  # The grey that a contrast turns around, above 1.0 and below it.
  @middle 0.5
  @middle_below 127 / 255

  # Raised to this power, every value but none at all is white.
  @nearly_zero 1.0e-9

  # imgix keeps light above white in Display P3, and drops only what is below
  # zero (measured on the live CDN, 2026-12-13).
  @no_ceiling 1.0e6

  @doc """
  Applies the four strengths, and the tint and sepia if there are any, to an
  image.

  ### Arguments

  * `image` is a `t:Vix.Vips.Image.t/0`.

  * `adjust` is an `Image.Plug.Pipeline.Operations.Adjust`. A field of `1.0`
    changes nothing.

  ### Returns

  * `{:ok, adjusted_image}`. An alpha band is kept as it is. A tint or sepia
    makes a colour image of a greyscale one, or

  * `{:error, reason}`.

  ### Example

      iex> image = Image.new!(1, 1, color: [100, 100, 100])
      iex> adjust = %Image.Plug.Pipeline.Operations.Adjust{method: :display_p3, brightness: 1.2}
      iex> {:ok, adjusted} = Image.Plug.Pipeline.DisplayP3Adjust.apply(image, adjust)
      iex> Image.get_pixel(adjusted, 0, 0)
      {:ok, [151, 151, 151]}

  """
  @spec apply(Vimage.t(), Operations.Adjust.t()) :: {:ok, Vimage.t()} | {:error, term()}
  def apply(%Vimage{} = image, %Operations.Adjust{tint: nil, sepia: nil} = adjust) do
    in_display_p3(image, &adjust_light(&1, adjust))
  end

  def apply(%Vimage{} = image, %Operations.Adjust{} = adjust) do
    with {:ok, image} <- in_color(image) do
      in_display_p3(image, &adjust_light(&1, adjust))
    end
  end

  @doc """
  Returns the colour imgix draws a border in on an image.

  On an image with a colour profile of its own, imgix writes the values of
  the colour in that profile, as they are, less what they have below zero in
  Display P3, its working space. The pure green of Adobe RGB, `#00ff00`,
  comes out as `#65fe00`, the green of Display P3. Light above white is
  kept, so the red and blue of Adobe RGB, which are brighter than those of
  Display P3, stay as they are. On any other image the colour is returned as
  it is.

  ### Arguments

  * `color` is a colour that `Image.Pixel.to_pixel/2` takes.

  * `image` is the `t:Vix.Vips.Image.t/0` the colour is drawn on.

  ### Returns

  * `{:ok, color}`, a hexadecimal colour with its alpha last when it is not
    opaque, or the colour given when the image has no profile of its own, or

  * `{:error, reason}`.

  ### Example

      iex> image = Image.new!(1, 1, color: [10, 20, 30])
      iex> Image.Plug.Pipeline.DisplayP3Adjust.border_color("#00ff00", image)
      {:ok, "#00ff00"}

  """
  @spec border_color(String.t(), Vimage.t()) :: {:ok, String.t()} | {:error, term()}
  def border_color(color, %Vimage{} = image) do
    if ICCProfile.required?(image) and Image.colorspace(image) in [:srgb, :rgb16] do
      in_display_p3_gamut(color, image)
    else
      {:ok, color}
    end
  end

  defp in_display_p3_gamut(color, image) do
    with {:ok, plain} <- Image.new(1, 1, bands: 4),
         {:ok, [red, green, blue, alpha]} <- Image.Pixel.to_pixel(plain, color),
         {:ok, profile} <- ICCProfile.embedded(image),
         {:ok, pixel} <- Image.new(1, 1, color: [red, green, blue]),
         {:ok, pixel} <- ICCProfile.put(pixel, profile),
         {:ok, light} <- light_of(pixel),
         {:ok, display_p3} <- recombine(light, @from_srgb),
         {:ok, kept} <- Operation.clamp(display_p3, max: @no_ceiling),
         {:ok, light} <- recombine(kept, @to_srgb),
         {:ok, light} <- Operation.copy(light, interpretation: :VIPS_INTERPRETATION_scRGB),
         {:ok, stored} <- ICCProfile.match(light, image, depth: 8),
         {:ok, values} <- Image.get_pixel(stored, 0, 0) do
      {:ok, hexadecimal(values, alpha)}
    end
  end

  # The light of a pixel in its own profile, as sRGB that may go below zero.
  defp light_of(pixel) do
    with {:ok, xyz} <-
           Operation.icc_import(pixel,
             embedded: true,
             pcs: :VIPS_PCS_XYZ,
             intent: :VIPS_INTENT_RELATIVE
           ) do
      Operation.colourspace(xyz, :VIPS_INTERPRETATION_scRGB)
    end
  end

  defp hexadecimal(values, 255) do
    "#" <> Base.encode16(:binary.list_to_bin(values), case: :lower)
  end

  defp hexadecimal(values, alpha) do
    hexadecimal(values ++ [alpha], 255)
  end

  defp in_color(image) do
    if Image.colorspace(image) in [:bw, :grey16] do
      Image.to_colorspace(image, :srgb)
    else
      {:ok, image}
    end
  end

  # Runs `function` on the light of the image in Display P3. It returns an
  # image of that light, or of the stored values in 16 bits.
  defp in_display_p3(image, function) do
    Image.without_alpha_band(image, fn colour ->
      if ICCProfile.required?(colour) do
        adjust_wide(colour, function)
      else
        Image.with_colorspace(colour, :srgb, &adjust_srgb(&1, function))
      end
    end)
  end

  # An image with a profile of its own goes to Display P3 and back by the
  # profiles, so no colour outside sRGB is lost.
  defp adjust_wide(image, function) do
    with {:ok, stored} <-
           Operation.icc_transform(image, "p3",
             embedded: true,
             depth: 16,
             intent: :VIPS_INTENT_RELATIVE
           ),
         {:ok, light} <- Operation.colourspace(stored, :VIPS_INTERPRETATION_scRGB),
         {:ok, toned} <- function.(light),
         {:ok, stored} <- Operation.colourspace(toned, :VIPS_INTERPRETATION_RGB16) do
      ICCProfile.match(stored, image, depth: 8)
    end
  end

  # The light of Display P3 to its stored values, which have the curve of
  # sRGB.
  defp adjust_light(light, adjust) do
    with {:ok, light} <- gamma(light, adjust.gamma),
         {:ok, light} <- tint(light, adjust.tint),
         {:ok, stored} <- Operation.colourspace(light, :VIPS_INTERPRETATION_RGB16),
         {:ok, toned} <- saturate_and_contrast(stored, adjust.saturation, adjust.contrast),
         {:ok, brighter} <- brighten(toned, adjust.brightness) do
      sepia(brighter, adjust.sepia)
    end
  end

  defp adjust_srgb(image, function) do
    with {:ok, light} <- Operation.colourspace(image, :VIPS_INTERPRETATION_scRGB),
         {:ok, light} <- recombine(light, @from_srgb),
         {:ok, toned} <- function.(light),
         {:ok, light} <- Operation.colourspace(toned, :VIPS_INTERPRETATION_scRGB),
         {:ok, light} <- recombine(light, @to_srgb),
         {:ok, stored} <- Operation.colourspace(light, :VIPS_INTERPRETATION_RGB16) do
      to_bytes(stored)
    end
  end

  # libvips rounds a value less evenly where it makes the bytes from light.
  defp to_bytes(stored) do
    with {:ok, scaled} <- Operation.linear(stored, [255 / @white], [0.0]),
         {:ok, rounded} <- Operation.round(scaled, :VIPS_OPERATION_ROUND_RINT),
         {:ok, bytes} <- Operation.cast(rounded, :VIPS_FORMAT_UCHAR) do
      Operation.copy(bytes, interpretation: :VIPS_INTERPRETATION_sRGB)
    end
  end

  defp gamma(light, gamma) when gamma == 1.0 do
    {:ok, light}
  end

  defp gamma(light, gamma) when gamma < 0 do
    Operation.linear(light, [0.0], [0.0])
  end

  defp gamma(light, gamma) do
    Operation.math2_const(light, :VIPS_OPERATION_MATH2_POW, [exponent(gamma)])
  end

  defp exponent(gamma) when gamma == 0 do
    @nearly_zero
  end

  defp exponent(gamma) do
    :math.pow(3, :math.log2(gamma))
  end

  defp tint(light, nil) do
    {:ok, light}
  end

  # With `d` as `2 * l - 1`, the two halves of the overlay are one sum:
  # `c * (1 - |d|) + (|d| + d) / 2`.
  defp tint(light, %Operations.Tint{color: color, strength: strength}) do
    color = from_generic(color)

    with {:ok, luminance} <- luminance(light),
         {:ok, from_middle} <- Operation.linear(luminance, [2.0], [-1.0]),
         {:ok, distance} <- Operation.abs(from_middle),
         {:ok, colored} <- Operation.linear(distance, Enum.map(color, &(0 - &1)), color),
         {:ok, both} <- Operation.add(distance, from_middle),
         {:ok, above} <- Operation.linear(both, [0.5], [0.0]),
         {:ok, tinted} <- Operation.add(colored, above) do
      mix(light, tinted, strength)
    end
  end

  defp from_generic(color) do
    light = Enum.map(color, &:math.pow(&1 / 255, @generic_gamma))

    for row <- @from_generic do
      row
      |> Enum.zip_with(light, &(&1 * &2))
      |> Enum.sum()
    end
  end

  defp sepia(stored, nil) do
    {:ok, stored}
  end

  defp sepia(stored, %Operations.Sepia{strength: strength}) do
    with {:ok, light} <- Operation.colourspace(stored, :VIPS_INTERPRETATION_scRGB),
         {:ok, luminance} <- luminance(light),
         {:ok, index} <- to_index(luminance),
         {:ok, table} <- sepia_table(),
         {:ok, toned} <- Operation.maplut(index, table) do
      mix(light, toned, strength)
    end
  end

  defp to_index(luminance) do
    with {:ok, scaled} <- Operation.linear(luminance, [@white / 1], [0.0]),
         {:ok, rounded} <- Operation.round(scaled, :VIPS_OPERATION_ROUND_RINT) do
      Operation.cast(rounded, :VIPS_FORMAT_USHORT)
    end
  end

  # The sepia of every luminance in 16 bits, as light.
  defp sepia_table do
    [highest | rest] =
      @sepia
      |> Enum.zip_with(& &1)
      |> Enum.reverse()

    with {:ok, identity} <- Operation.identity(ushort: true, size: @white + 1),
         {:ok, unit} <- Operation.linear(identity, [1 / @white], [0.0]),
         {:ok, encoded} <-
           Operation.math2_const(unit, :VIPS_OPERATION_MATH2_POW, [1 / @sepia_gamma]),
         {:ok, start} <- Operation.linear(encoded, [0.0, 0.0, 0.0], highest),
         {:ok, polynomial} <- horner(start, encoded, rest),
         {:ok, none} <- Operation.linear(polynomial, [0.0], [0.0]),
         {:ok, positive} <- Operation.maxpair(polynomial, none) do
      Operation.math2_const(positive, :VIPS_OPERATION_MATH2_POW, [@sepia_gamma])
    end
  end

  defp horner(sum, _variable, []) do
    {:ok, sum}
  end

  defp horner(sum, variable, [constants | rest]) do
    with {:ok, product} <- Operation.multiply(sum, variable),
         {:ok, next} <- Operation.linear(product, [1.0], constants) do
      horner(next, variable, rest)
    end
  end

  defp luminance(light) do
    recombine(light, [@grey])
  end

  defp mix(_light, toned, strength) when strength == 1.0 do
    Operation.copy(toned, interpretation: :VIPS_INTERPRETATION_scRGB)
  end

  defp mix(light, toned, strength) do
    with {:ok, kept} <- Operation.linear(light, [1.0 - strength], [0.0]),
         {:ok, added} <- Operation.linear(toned, [strength / 1], [0.0]),
         {:ok, mixed} <- Operation.add(kept, added) do
      Operation.copy(mixed, interpretation: :VIPS_INTERPRETATION_scRGB)
    end
  end

  # Both are sums on the same stored values, so one matrix holds them.
  defp saturate_and_contrast(image, saturation, contrast)
       when saturation == 1.0 and contrast == 1.0 do
    {:ok, image}
  end

  defp saturate_and_contrast(image, saturation, contrast) do
    with {:ok, mixed} <- recombine(image, mix_with_grey(saturation)),
         {:ok, toned} <-
           Operation.linear(mixed, [contrast / 1], [middle(contrast) * @white * (1 - contrast)]) do
      to_stored(toned)
    end
  end

  defp middle(contrast) when contrast < 1 do
    @middle_below
  end

  defp middle(_contrast) do
    @middle
  end

  defp brighten(image, brightness) when brightness == 1.0 do
    {:ok, image}
  end

  defp brighten(image, brightness) do
    with {:ok, brighter} <- Operation.linear(image, [1.0], [(brightness - 1) * @white]) do
      to_stored(brighter)
    end
  end

  # Clips to the range of the stored values.
  defp to_stored(image) do
    with {:ok, rounded} <- Operation.round(image, :VIPS_OPERATION_ROUND_RINT),
         {:ok, clipped} <- Operation.cast(rounded, :VIPS_FORMAT_USHORT) do
      Operation.copy(clipped, interpretation: :VIPS_INTERPRETATION_RGB16)
    end
  end

  defp recombine(image, rows) do
    with {:ok, matrix} <- Vimage.new_matrix_from_array(3, length(rows), rows) do
      Operation.recomb(image, matrix)
    end
  end

  defp mix_with_grey(saturation) do
    for row <- 0..2 do
      for {weight, column} <- Enum.with_index(@grey) do
        if row == column do
          weight * (1 - saturation) + saturation
        else
          weight * (1 - saturation)
        end
      end
    end
  end
end
