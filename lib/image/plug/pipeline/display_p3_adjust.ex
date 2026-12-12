defmodule Image.Plug.Pipeline.DisplayP3Adjust do
  @moduledoc """
  Applies an `Image.Plug.Pipeline.Ops.Adjust` whose `:method` is
  `:display_p3`, the way imgix does.

  imgix converts the image to the Display P3 colour space, works on a value
  `v` from 0 to 1 of each channel, and converts the result back. The four
  strengths apply in this order, whatever their order in the URL:

  * gamma raises `v`, as light, to the power `3 ** log2(gamma)`. A gamma
    above `1.0` is therefore darker and `2.0` is the cube. `0.0` is white,
    except for black, and anything below it is black.

  * saturation is `grey + (v - grey) * saturation`, where `v` is the value
    as it is stored and the grey is `0.2126 R + 0.7152 G + 0.0722 B` of the
    stored values.

  * contrast is `(v - 0.5) * contrast + 0.5` on the stored value, with
    `127 / 255` in place of `0.5` for a contrast below `1.0`.

  * brightness is `v + brightness - 1`, after the contrast is clipped to the
    range of `v`.

  A strength below `0.0` carries on along the same line: it turns the colours
  or the tones around. The formulas were fitted to the output of the live CDN.

  """

  alias Image.ICCProfile
  alias Image.Plug.Pipeline.Ops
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

  # The share of each channel in the grey.
  @grey [0.2126, 0.7152, 0.0722]

  # The largest value of 16 bits, which hold the stored values.
  @white 65_535

  # The grey that a contrast turns around, above 1.0 and below it.
  @middle 0.5
  @middle_below 127 / 255

  # Raised to this power, every value but none at all is white.
  @nearly_zero 1.0e-9

  @doc """
  Applies the four strengths to an image.

  ### Arguments

  * `image` is a `t:Vix.Vips.Image.t/0`.

  * `adjust` is an `Image.Plug.Pipeline.Ops.Adjust`. A field of `1.0`
    changes nothing.

  ### Returns

  * `{:ok, adjusted_image}`. An alpha band is kept as it is, or

  * `{:error, reason}`.

  ### Example

      iex> image = Image.new!(1, 1, color: [100, 100, 100])
      iex> adjust = %Image.Plug.Pipeline.Ops.Adjust{method: :display_p3, brightness: 1.2}
      iex> {:ok, adjusted} = Image.Plug.Pipeline.DisplayP3Adjust.apply(image, adjust)
      iex> Image.get_pixel(adjusted, 0, 0)
      {:ok, [151, 151, 151]}

  """
  @spec apply(Vimage.t(), Ops.Adjust.t()) :: {:ok, Vimage.t()} | {:error, term()}
  def apply(%Vimage{} = image, %Ops.Adjust{} = adjust) do
    Image.without_alpha_band(image, fn colour ->
      if ICCProfile.required?(colour) do
        adjust_wide(colour, adjust)
      else
        Image.with_colorspace(colour, :srgb, &adjust_srgb(&1, adjust))
      end
    end)
  end

  # An image with a profile of its own goes to Display P3 and back by the
  # profiles, so no colour outside sRGB is lost.
  defp adjust_wide(image, adjust) do
    with {:ok, stored} <-
           Operation.icc_transform(image, "p3",
             embedded: true,
             depth: 16,
             intent: :VIPS_INTENT_RELATIVE
           ),
         {:ok, toned} <- adjust_stored(stored, adjust) do
      ICCProfile.match(toned, image, depth: 8)
    end
  end

  defp adjust_stored(stored, adjust) do
    with {:ok, light} <- Operation.colourspace(stored, :VIPS_INTERPRETATION_scRGB) do
      adjust_light(light, adjust)
    end
  end

  # The light of Display P3 to its stored values, which have the curve of
  # sRGB.
  defp adjust_light(light, adjust) do
    with {:ok, light} <- gamma(light, adjust.gamma),
         {:ok, stored} <- Operation.colourspace(light, :VIPS_INTERPRETATION_RGB16),
         {:ok, toned} <- saturate_and_contrast(stored, adjust.saturation, adjust.contrast) do
      brighten(toned, adjust.brightness)
    end
  end

  defp adjust_srgb(image, adjust) do
    with {:ok, light} <- Operation.colourspace(image, :VIPS_INTERPRETATION_scRGB),
         {:ok, light} <- recombine(light, @from_srgb),
         {:ok, toned} <- adjust_light(light, adjust),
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
    with {:ok, matrix} <- Vimage.new_matrix_from_array(3, 3, rows) do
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
