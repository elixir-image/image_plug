defmodule Image.Plug.Pipeline.ColorProfileTest do
  use ExUnit.Case, async: true

  alias Image.ICCProfile
  alias Image.Plug.Pipeline
  alias Image.Plug.Pipeline.{ColorProfile, Interpreter, Operations}
  alias Vix.Vips.Image, as: Vimage
  alias Vix.Vips.Operation

  doctest ColorProfile

  @red [200, 50, 20]
  @landscape Path.expand("../../../fixtures/images/landscape.jpg", __DIR__)
  # The same colour in Display P3.
  @red_in_p3 [184, 63, 36]

  defp wide(color) do
    {:ok, image} =
      20
      |> Image.new!(20, color: color)
      |> Image.to_colorspace(:p3, [])

    image
  end

  defp with_field(image, profile) do
    {:ok, tagged} = ICCProfile.put(image, profile)
    tagged
  end

  defp without_field(image) do
    {:ok, untagged} = ICCProfile.remove(image)
    untagged
  end

  defp field(image) do
    ICCProfile.embedded(image)
  end

  defp assert_close(actual, expected, tolerance) do
    for {channel, wanted} <- Enum.zip(actual, expected) do
      assert_in_delta channel, wanted, tolerance, "#{inspect(actual)} is not #{inspect(expected)}"
    end
  end

  describe "e_grayscale of Cloudinary" do
    # As the live CDN does: the grey of the stored values, without a profile.
    test "takes the stored values and drops the profile" do
      operation = %Operations.Adjust{method: :luma, saturation: 0.0}

      pipeline = %Pipeline{
        operations: [operation],
        output: %Operations.Format{color_profile: :keep}
      }

      assert {:ok, grey} = Interpreter.execute(pipeline, wide(@red))

      refute ICCProfile.required?(grey)
      assert_close(Image.get_pixel!(grey, 0, 0), [87, 87, 87], 1)
    end
  end

  describe "prepare/2" do
    test "converts an image with a profile of its own to sRGB" do
      image = wide(@red)
      assert_close(Image.get_pixel!(image, 0, 0), @red_in_p3, 1)

      assert {:ok, srgb} = ColorProfile.prepare(image, :srgb)
      assert_close(Image.get_pixel!(srgb, 0, 0), @red, 1)
      refute ICCProfile.required?(srgb)
    end

    test "leaves an RGB image as it is when it is to keep its profile" do
      image = wide(@red)
      assert {:ok, ^image} = ColorProfile.prepare(image, :keep)
    end

    test "keeps the transparency, and 16 bits a channel" do
      assert {:ok, srgb} = ColorProfile.prepare(wide(@red ++ [77]), :srgb)
      assert [_red, _green, _blue, 77] = Image.get_pixel!(srgb, 0, 0)

      {:ok, deep} = Operation.colourspace(wide(@red), :VIPS_INTERPRETATION_RGB16)
      assert {:ok, srgb} = ColorProfile.prepare(deep, :srgb)
      assert Vimage.format(srgb) == :VIPS_FORMAT_USHORT
      assert_close(Enum.map(Image.get_pixel!(srgb, 0, 0), &(&1 / 256)), @red, 2)
    end

    test "leaves an image whose profile is sRGB or cannot be read as it is" do
      {:ok, srgb_profile} = ICCProfile.embedded(Image.open!(@landscape))

      for profile <- [srgb_profile, "nonsense"], mode <- [:srgb, :keep] do
        tagged = with_field(Image.new!(2, 2, color: @red), profile)
        assert {:ok, ^tagged} = ColorProfile.prepare(tagged, mode)
      end
    end

    test "converts CMYK to sRGB, with a profile or without" do
      {:ok, cmyk} =
        4
        |> Image.new!(4, color: @red)
        |> Image.to_colorspace(:cmyk)

      for image <- [cmyk, without_field(cmyk)], mode <- [:srgb, :keep] do
        assert {:ok, prepared} = ColorProfile.prepare(image, mode)
        assert Vimage.interpretation(prepared) == :VIPS_INTERPRETATION_sRGB
        assert Image.bands(prepared) == 3
        refute ICCProfile.required?(prepared)
        assert_close(Image.get_pixel!(prepared, 0, 0), @red, 40)
      end
    end

    test "keeps a grey image grey" do
      {:ok, grey} =
        4
        |> Image.new!(4, color: [100, 100, 100])
        |> Image.to_colorspace(:bw)

      for mode <- [:srgb, :keep] do
        assert {:ok, prepared} = ColorProfile.prepare(grey, mode)
        assert Image.bands(prepared) == 1
        assert Image.get_pixel!(prepared, 0, 0) == [100]
      end
    end
  end

  describe "a pipeline that keeps the profile" do
    @operations [
      %Operations.Resize{width: 10},
      %Operations.Resize{width: 12, height: 10, fit: :pad, background: "#ff0000"},
      %Operations.Resize{width: 12, height: 10, fit: :cover},
      %Operations.Crop{x: 0, y: 0, width: 10, height: 10},
      %Operations.Rotate{angle: 90},
      %Operations.Rotate{angle: 7},
      %Operations.Flip{direction: :both},
      %Operations.Trim{mode: :explicit, top: 1, right: 1, bottom: 1, left: 1},
      %Operations.Background{color: "#00ff00"},
      %Operations.Border{color: "#ff0000", top: 1, right: 1, bottom: 1, left: 1},
      %Operations.Adjust{brightness: 1.1, contrast: 1.1, gamma: 1.1, saturation: 1.1},
      %Operations.Adjust{method: :encoded, brightness: 1.1, saturation: 1.5},
      %Operations.Adjust{method: :display_p3, brightness: 1.1, saturation: 1.5},
      %Operations.Adjust{method: :hsl, brightness: 1.1, contrast: 1.5},
      %Operations.Sharpen{sigma: 1.0},
      %Operations.Sharpen{method: :unsharp_mask, sigma: 1.0, amount: 1.0, light: :linear},
      %Operations.Blur{sigma: 1.0},
      %Operations.Blur{sigma: 1.0, light: :linear, edges: :mirror, mask: :full},
      %Operations.Enhance{},
      %Operations.Equalize{},
      %Operations.Sepia{strength: 0.5},
      %Operations.Tint{color: [200, 50, 20]},
      %Operations.Sepia{method: :threshold, strength: 0.8},
      %Operations.Sepia{method: :display_p3, strength: 0.5},
      %Operations.Tint{method: :display_p3, color: [200, 50, 20], strength: 0.5},
      %Operations.Adjust{
        method: :display_p3,
        contrast: 1.2,
        tint: %Operations.Tint{method: :display_p3, color: [200, 50, 20]},
        sepia: %Operations.Sepia{method: :display_p3, strength: 0.5}
      },
      %Operations.ReplaceColor{to: "#00ff00", from: :auto},
      %Operations.Posterize{levels: 5},
      %Operations.Pixelate{scale: 0.2},
      %Operations.Vignette{strength: 0.5},
      %Operations.Fade{edges: [:top], length: 0.1},
      %Operations.Rounded{radius: 3},
      %Operations.DropShadow{sigma: 1.0, dx: 0, dy: 1},
      %Operations.Opacity{factor: 0.5},
      %Operations.Draw{layers: [%Operations.Draw.Layer{source: :layer, width: 5}]}
    ]

    test "keeps it through every operation" do
      resolve = fn :layer -> {:ok, Image.new!(5, 5, color: @red)} end

      for image <- [wide(@red), wide(@red ++ [200])], operation <- @operations do
        pipeline = Pipeline.new(output: %Operations.Format{color_profile: :keep})

        assert {:ok, result} =
                 pipeline
                 |> Pipeline.append(operation)
                 |> Interpreter.execute(image, resolve_layer_source: resolve)

        assert field(result) == field(image), inspect(operation)
      end
    end

    # As on imgix and Cloudinary, measured 2026-12-12.
    test "writes a colour of the URL as it is" do
      border = %{top: 2, right: 2, bottom: 2, left: 2}

      for {operation, {x, y}} <- [
            {struct!(%Operations.Border{color: "#c83214"}, border), {0, 0}},
            {struct!(%Operations.Border{color: "#c83214", order: :last}, border), {0, 0}},
            {%Operations.Resize{width: 40, height: 20, fit: :pad, background: "#c83214"}, {0, 0}},
            {%Operations.ReplaceColor{from: "#ffffff", to: "#c83214"}, {5, 5}}
          ] do
        pipeline = %Pipeline{
          operations: [operation],
          output: %Operations.Format{color_profile: :keep}
        }

        assert {:ok, result} = Interpreter.execute(pipeline, wide(:white))
        assert @red == Enum.take(Image.get_pixel!(result, x, y), 3), inspect(operation)
      end

      pipeline = %Pipeline{
        operations: [%Operations.Background{color: "#c83214"}],
        output: %Operations.Format{color_profile: :keep}
      }

      assert {:ok, result} = Interpreter.execute(pipeline, wide([255, 255, 255, 0]))
      assert @red == Enum.take(Image.get_pixel!(result, 5, 5), 3)
    end

    # Runs `operation` and returns the values of the result, as bytes.
    defp values(operation, image, mode, layer \\ nil) do
      pipeline = %Pipeline{
        operations: [operation],
        output: %Operations.Format{color_profile: mode}
      }

      options = [resolve_layer_source: fn :layer -> {:ok, layer} end]

      assert {:ok, result} = Interpreter.execute(pipeline, image, options)
      assert {:ok, binary} = Vimage.write_to_binary(result)
      {Image.shape(result), binary}
    end

    defp color_operations do
      for color <- ["#c83214", "#c8321480"],
          operation <- [
            %Operations.Background{color: color},
            %Operations.Background{color: color, jpeg: :drop_opacity},
            %Operations.Border{color: color, top: 2, right: 2, bottom: 2, left: 2},
            %Operations.Border{
              color: color,
              top: 2,
              right: 2,
              bottom: 2,
              left: 2,
              placement: :inside
            },
            %Operations.Border{color: color, top: 2, right: 2, bottom: 2, left: 2, radius: 6},
            %Operations.Resize{width: 40, height: 20, fit: :pad, background: color},
            %Operations.Rotate{angle: 20, opaque_corners: color},
            %Operations.ReplaceColor{from: "#b83f24", to: color},
            %Operations.Tint{color: @red},
            %Operations.DropShadow{color: @red, sigma: 1.0, dx: 1, dy: 1}
          ] do
        operation
      end
    end

    test "gives the values that it would without a profile, whatever writes the colour" do
      for image <- [wide(@red), wide(@red ++ [128])], operation <- color_operations() do
        assert values(operation, image, :keep) == values(operation, without_field(image), :keep),
               inspect(operation)
      end
    end

    test "compares a colour to trim with the values of the image" do
      {:ok, framed} =
        10
        |> Image.new!(10, color: :white)
        |> Image.embed(20, 20, background: @red)

      {:ok, profile} = ICCProfile.embedded(wide(@red))
      operation = %Operations.Trim{mode: :border, color: @red, threshold: 5}
      assert {{10, 10, 3}, _binary} = values(operation, with_field(framed, profile), :keep)
    end

    test "draws a layer as if it were in sRGB already, unless profiles are kept" do
      overlay = wide(@red ++ [128])
      {:ok, converted} = ColorProfile.prepare(overlay, :srgb)
      base = Image.new!(20, 20, color: :white)

      for operations <- [
            [],
            [%Operations.Background{color: "#1432c8"}],
            [%Operations.Adjust{saturation: 0.5}]
          ] do
        layer = %Operations.Draw.Layer{
          source: :layer,
          operations: operations,
          background: "#14c83280"
        }

        operation = %Operations.Draw{layers: [layer]}

        assert values(operation, base, :srgb, overlay) ==
                 values(operation, base, :srgb, converted)
      end
    end

    test "draws a layer in its own colours, one with operations too" do
      resolve = fn :layer -> {:ok, Image.new!(5, 5, color: @red)} end

      for operations <- [[], [%Operations.Flip{direction: :horizontal}]],
          {mode, expected} <- [keep: @red_in_p3, srgb: @red] do
        layer = %Operations.Draw.Layer{
          source: :layer,
          operations: operations,
          position: {:offset, %{left: 0, top: 0}}
        }

        pipeline = %Pipeline{
          operations: [%Operations.Draw{layers: [layer]}],
          output: %Operations.Format{color_profile: mode}
        }

        assert {:ok, result} =
                 Interpreter.execute(pipeline, wide(:white), resolve_layer_source: resolve)

        assert_close(Image.get_pixel!(result, 1, 1), expected, 1)
        assert_close(Image.get_pixel!(result, 15, 15), [255, 255, 255], 1)
      end
    end

    test "ends at a conversion to another colour space" do
      for {target, bands} <- [srgb: 3, bw: 1] do
        pipeline = %Pipeline{
          operations: [%Operations.Colorspace{target: target}],
          output: %Operations.Format{color_profile: :keep}
        }

        assert {:ok, result} = Interpreter.execute(pipeline, wide(@red))
        assert Image.bands(result) == bands
        refute ICCProfile.required?(result)

        if target == :srgb do
          assert_close(Image.get_pixel!(result, 0, 0), @red, 1)
        end
      end
    end
  end
end
