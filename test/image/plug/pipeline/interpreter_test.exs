defmodule Image.Plug.Pipeline.InterpreterTest do
  use ExUnit.Case, async: true

  alias Image.Plug.{Error, Pipeline}
  alias Image.Plug.Pipeline.Interpreter
  alias Image.Plug.Pipeline.Operations

  doctest Interpreter

  @fixture Path.expand("../../../fixtures/images/sample.jpg", __DIR__)
  @portrait Path.expand("../../../fixtures/images/portrait.jpg", __DIR__)
  @landscape Path.expand("../../../fixtures/images/landscape.jpg", __DIR__)

  @half_red "#ff000080"

  @blended [[255, 0, 0, 128], [255, 170, 170, 192], [255, 255, 255, 255]]

  @watermark Path.expand("../../../fixtures/images/watermark.png", __DIR__)

  @blue [0, 0, 255]

  @animated Path.expand("../../../fixtures/images/animated.webp", __DIR__)

  @red [255, 0, 0]

  @green [0, 255, 0]

  # sample.jpg is 640x480 (307_200 pixels).
  @limit [max_pixels: 400_000]

  setup do
    {:ok, image} = Image.open(@fixture)
    %{image: image}
  end

  test "no operations returns the input image unchanged", %{image: image} do
    assert {:ok, ^image} = Interpreter.execute(Pipeline.new(), image)
  end

  test "Resize :contain shrinks to fit", %{image: image} do
    pipeline =
      Pipeline.new()
      |> Pipeline.append(%Operations.Resize{width: 200, height: 200, fit: :contain})

    assert {:ok, resized} = Interpreter.execute(pipeline, image)

    # contain preserves aspect ratio: width or height equals 200
    assert Image.width(resized) <= 200
    assert Image.height(resized) <= 200
    assert Image.width(resized) == 200 or Image.height(resized) == 200
  end

  test "Resize :cover fills the box exactly", %{image: image} do
    pipeline =
      Pipeline.new()
      |> Pipeline.append(%Operations.Resize{width: 200, height: 200, fit: :cover})

    assert {:ok, resized} = Interpreter.execute(pipeline, image)
    assert Image.width(resized) == 200
    assert Image.height(resized) == 200
  end

  test "Resize :squeeze stretches to exact dimensions", %{image: image} do
    pipeline =
      Pipeline.new()
      |> Pipeline.append(%Operations.Resize{width: 200, height: 100, fit: :squeeze})

    assert {:ok, resized} = Interpreter.execute(pipeline, image)
    assert Image.width(resized) == 200
    assert Image.height(resized) == 100
  end

  test "Resize :scale_down does not upscale", %{image: image} do
    huge =
      Pipeline.new()
      |> Pipeline.append(%Operations.Resize{width: 5000, height: 5000, fit: :scale_down})

    assert {:ok, resized} = Interpreter.execute(huge, image)
    assert Image.width(resized) <= Image.width(image)
    assert Image.height(resized) <= Image.height(image)
  end

  test "Resize :pad embeds the image in the requested canvas", %{image: image} do
    pipeline =
      Pipeline.new()
      |> Pipeline.append(%Operations.Resize{width: 300, height: 300, fit: :pad})

    assert {:ok, padded} = Interpreter.execute(pipeline, image)
    assert Image.width(padded) == 300
    assert Image.height(padded) == 300
  end

  test "Resize with only width preserves aspect ratio", %{image: image} do
    pipeline =
      Pipeline.new()
      |> Pipeline.append(%Operations.Resize{width: 320, fit: :contain})

    assert {:ok, resized} = Interpreter.execute(pipeline, image)
    assert Image.width(resized) == 320
    # 640x480 source -> 320 wide should give ~240 tall
    assert Image.height(resized) in 230..250
  end

  test "Rotate 90 swaps width and height", %{image: image} do
    pipeline =
      Pipeline.new()
      |> Pipeline.append(%Operations.Rotate{angle: 90})

    assert {:ok, rotated} = Interpreter.execute(pipeline, image)
    assert Image.width(rotated) == Image.height(image)
    assert Image.height(rotated) == Image.width(image)
  end

  test "Flip :horizontal preserves dimensions", %{image: image} do
    pipeline =
      Pipeline.new()
      |> Pipeline.append(%Operations.Flip{direction: :horizontal})

    assert {:ok, flipped} = Interpreter.execute(pipeline, image)
    assert Image.width(flipped) == Image.width(image)
    assert Image.height(flipped) == Image.height(image)
  end

  test "Flip :both runs both axes", %{image: image} do
    pipeline =
      Pipeline.new()
      |> Pipeline.append(%Operations.Flip{direction: :both})

    assert {:ok, flipped} = Interpreter.execute(pipeline, image)
    assert Image.width(flipped) == Image.width(image)
    assert Image.height(flipped) == Image.height(image)
  end

  test "Trim explicit leaves at least a pixel, and refuses to remove the whole image", %{
    image: image
  } do
    width = Image.width(image)
    trim = %Operations.Trim{mode: :explicit, top: 0, right: 0, bottom: 0, left: width - 1}

    run = fn operation ->
      Pipeline.new()
      |> Pipeline.append(operation)
      |> Interpreter.execute(image)
    end

    assert {:ok, column} = run.(trim)
    assert Image.width(column) == 1

    for operation <- [
          %{trim | left: width},
          %{trim | right: 1},
          %{trim | left: 0, top: 999_999_999},
          %{trim | left: 0, top: 300, bottom: 300}
        ] do
      assert {:error, %Error{tag: :invalid_option}} = run.(operation)
    end
  end

  test "Trim explicit removes the requested border", %{image: image} do
    pipeline =
      Pipeline.new()
      |> Pipeline.append(%Operations.Trim{
        mode: :explicit,
        top: 10,
        right: 10,
        bottom: 10,
        left: 10
      })

    assert {:ok, trimmed} = Interpreter.execute(pipeline, image)
    assert Image.width(trimmed) == Image.width(image) - 20
    assert Image.height(trimmed) == Image.height(image) - 20
  end

  test "Trim border on a uniform image returns it unchanged" do
    uniform = Image.new!(64, 48, color: :white)
    pipeline = Pipeline.append(Pipeline.new(), %Operations.Trim{mode: :border})

    assert {:ok, ^uniform} = Interpreter.execute(pipeline, uniform)
  end

  test "Trim border removes a uniform border", %{image: image} do
    framed =
      Image.embed!(image, Image.width(image) + 40, Image.height(image) + 40, background: :white)

    pipeline = Pipeline.append(Pipeline.new(), %Operations.Trim{mode: :border})

    assert {:ok, trimmed} = Interpreter.execute(pipeline, framed)
    assert Image.width(trimmed) < Image.width(framed)
    assert Image.height(trimmed) < Image.height(framed)
  end

  test "Adjust no-operation (all 1.0) is identity", %{image: image} do
    pipeline =
      Pipeline.new()
      |> Pipeline.append(%Operations.Adjust{})

    assert {:ok, _adjusted} = Interpreter.execute(pipeline, image)
  end

  test "Adjust with non-default brightness produces a new image", %{image: image} do
    pipeline =
      Pipeline.new()
      |> Pipeline.append(%Operations.Adjust{brightness: 1.2})

    assert {:ok, _adjusted} = Interpreter.execute(pipeline, image)
  end

  test "Adjust has the strengths of Cloudflare for a Cloudflare URL" do
    for {options, expected} <- [
          {"brightness=1.5", [15, 150, 255]},
          {"contrast=1.5", [0, 86, 236]},
          {"gamma=2", [50, 160, 226]},
          {"contrast=0.5,brightness=1.5,gamma=2", [102, 184, 233]},
          {"brightness=0,contrast=0,gamma=0", [10, 100, 200]}
        ] do
      {:ok, parsed} = Image.Plug.Provider.Cloudflare.Options.parse(options)
      {:ok, pipeline} = Image.Plug.Pipeline.Normaliser.normalise(parsed)
      {:ok, adjusted} = Interpreter.execute(pipeline, Image.new!(4, 4, color: [10, 100, 200]))
      assert Image.get_pixel!(adjusted, 1, 1) == expected
    end
  end

  test "Adjust has the strengths of imgix for an imgix URL, and of Cloudinary for its own" do
    for {options, parser, color, expected} <- [
          {"bri=20", Image.Plug.Provider.Imgix.Options, [107, 80, 49], [158, 131, 101]},
          {"gam=20", Image.Plug.Provider.Imgix.Options, [179, 217, 237], [158, 205, 231]},
          {"bri=0&con=0&sat=0&gam=0", Image.Plug.Provider.Imgix.Options, [1, 2, 3], [1, 2, 3]},
          {"e_contrast:60", Image.Plug.Provider.Cloudinary.Options, [209, 58, 33], [232, 33, 14]},
          {"e_gamma:60,e_contrast:60", Image.Plug.Provider.Cloudinary.Options, [209, 58, 33],
           [232, 33, 14]}
        ] do
      {:ok, parsed} = parser.parse(options)
      {:ok, pipeline} = Image.Plug.Pipeline.Normaliser.normalise(parsed)
      {:ok, adjusted} = Interpreter.execute(pipeline, Image.new!(4, 4, color: color))

      for {channel, wanted} <- Enum.zip(Image.get_pixel!(adjusted, 1, 1), expected) do
        assert_in_delta channel, wanted, 1
      end
    end
  end

  test "Sharpen and Blur run cleanly", %{image: image} do
    pipeline =
      Pipeline.new()
      |> Pipeline.append(%Operations.Sharpen{sigma: 1.0})
      |> Pipeline.append(%Operations.Blur{sigma: 1.0})

    assert {:ok, _result} = Interpreter.execute(pipeline, image)
  end

  test "Background flattens transparency against the given colour", %{image: image} do
    pipeline =
      Pipeline.new()
      |> Pipeline.append(%Operations.Background{color: "#ff0000"})

    assert {:ok, _flattened} = Interpreter.execute(pipeline, image)
  end

  test "Border embeds the image in a larger canvas", %{image: image} do
    pipeline =
      Pipeline.new()
      |> Pipeline.append(%Operations.Border{
        color: "#ff0000",
        top: 5,
        right: 10,
        bottom: 15,
        left: 20
      })

    assert {:ok, bordered} = Interpreter.execute(pipeline, image)
    assert Image.width(bordered) == Image.width(image) + 30
    assert Image.height(bordered) == Image.height(image) + 20
  end

  test "Resize with dpr=2 doubles target dimensions", %{image: image} do
    pipeline =
      Pipeline.new()
      |> Pipeline.append(%Operations.Resize{width: 100, height: 100, fit: :cover, dpr: 2})

    assert {:ok, resized} = Interpreter.execute(pipeline, image)
    assert Image.width(resized) == 200
    assert Image.height(resized) == 200
  end

  test "Resize fit=cover with gravity=:north_west crops to top-left", %{image: image} do
    pipeline =
      Pipeline.new()
      |> Pipeline.append(%Operations.Resize{
        width: 200,
        height: 100,
        fit: :cover,
        gravity: :north_west
      })

    assert {:ok, resized} = Interpreter.execute(pipeline, image)
    assert Image.width(resized) == 200
    assert Image.height(resized) == 100
  end

  # Every colour here is the one that the live CDNs give, measured 2026-12-12.
  describe "the gain map of an UltraHDR source" do
    # A fixture that Image generates: a picture of 480x260 in Display P3 with a
    # map of 240x130 that brightens all of the picture but its darkest parts.
    @ultra_hdr Path.expand("../../../fixtures/images/gain_map.jpg", __DIR__)
    @red_sides %{color: "#ff0000", top: 20, right: 20, bottom: 20, left: 20}

    defp gain_map_after(operation, source \\ Image.open!(@ultra_hdr)) do
      pipeline = %Pipeline{
        operations: List.wrap(operation),
        output: %Operations.Format{color_profile: :keep}
      }

      resolve = fn _source -> Image.new(40, 40, color: [0, 0, 255]) end
      options = [output_format: :jpeg, resolve_layer_source: resolve]

      assert {:ok, output} = Interpreter.execute(pipeline, source, options)
      assert {:ok, gain_map} = Image.GainMap.gain_map(output)
      gain_map
    end

    defp red_border(sides) do
      struct!(Operations.Border, Map.merge(@red_sides, sides))
    end

    test "adds no light under a border drawn inside the image" do
      for color <- ["#ff0000", "#ff000080"] do
        map = gain_map_after(red_border(%{placement: :inside, color: color}))

        for {x, y} <- [{4, 60}, {235, 60}, {120, 4}, {120, 125}] do
          assert Image.get_pixel!(map, x, y) == [0]
        end
      end
    end

    test "stays in line with the image inside that border" do
      before = gain_map_after(nil)
      map = gain_map_after(red_border(%{placement: :inside}))

      # A bright rectangle, its edge and the ground below it.
      for {x, y} <- [{50, 40}, {22, 40}, {28, 40}, {120, 100}] do
        [expected] = Image.get_pixel!(before, x, y)
        [actual] = Image.get_pixel!(map, x, y)
        assert_in_delta actual, expected, 3
      end
    end

    test "goes where a border covers everything, or a colour shows through the image" do
      for operation <- [
            red_border(%{placement: :inside, top: 130, bottom: 130}),
            %Operations.Opacity{factor: 0.5},
            %Operations.Fade{edges: [:top], length: 0.2},
            %Operations.ReplaceColor{to: "#00ff00", from: "#e8e8e8"},
            %Operations.Draw{layers: [%Operations.Draw.Layer{source: :layer}]}
          ] do
        assert is_nil(gain_map_after(operation)), inspect(operation)
      end
    end

    test "follows the geometry of the image, and is dark around it" do
      for {operation, size} <- [
            {%Operations.Resize{width: 240}, {120, 65}},
            {%Operations.Crop{x: 0, y: 0, width: 200, height: 100}, {100, 50}},
            {%Operations.Rotate{angle: 90}, {130, 240}}
          ] do
        {width, height, 1} = Image.shape(gain_map_after(operation))
        assert_in_delta width, elem(size, 0), 1
        assert_in_delta height, elem(size, 1), 1
      end

      for operation <- [
            red_border(%{placement: :outside}),
            %Operations.Resize{width: 400, height: 400, fit: :pad, background: "red"},
            %Operations.Rotate{angle: 20}
          ] do
        assert Image.get_pixel!(gain_map_after(operation), 2, 2) == [0]
      end
    end

    test "is left out of an image that has none" do
      image = Image.new!(60, 60, color: [10, 20, 30])
      assert is_nil(gain_map_after(red_border(%{placement: :inside}), image))
      assert is_nil(gain_map_after(%Operations.Opacity{factor: 0.5}, image))
    end
  end

  describe "Background with a translucent colour" do
    # Clear, half transparent white and opaque white, 10 pixels wide each.
    defp steps do
      [0, 128, 255]
      |> Enum.map(&Image.new!(10, 10, color: [255, 255, 255, &1]))
      |> Image.join!(across: 3)
    end

    defp filled(image, operation, format) do
      options = [output_format: format]

      assert {:ok, filled} =
               Interpreter.execute(%Pipeline{operations: [operation]}, image, options)

      filled
    end

    defp assert_steps(image, expected) do
      for {x, color} <- Enum.zip([5, 15, 25], expected) do
        pixel = Image.get_pixel!(image, x, 5)
        assert length(pixel) == length(color)

        for {channel, wanted} <- Enum.zip(pixel, color) do
          assert_in_delta channel, wanted, 1, "#{inspect(pixel)} is not #{inspect(color)}"
        end
      end
    end

    test "leaves the image as translucent as the colour" do
      for jpeg <- [:blend, :opaque, :drop_opacity], format <- [:png, :webp] do
        steps()
        |> filled(%Operations.Background{color: @half_red, jpeg: jpeg}, format)
        |> assert_steps(@blended)
      end

      # An overlay is never a JPEG of its own.
      operation = %Operations.Background{color: @half_red}
      assert_steps(filled(steps(), operation, nil), @blended)
    end

    test "becomes what the CDN makes of it in a JPEG" do
      opaque = [[255, 0, 0], [255, 128, 128], [255, 255, 255]]
      dropped = [[255, 0, 0], [255, 170, 170], [255, 255, 255]]

      for format <- [:jpeg, :baseline_jpeg],
          {jpeg, expected} <- [blend: @blended, opaque: opaque, drop_opacity: dropped] do
        steps()
        |> filled(%Operations.Background{color: @half_red, jpeg: jpeg}, format)
        |> assert_steps(expected)
      end
    end

    test "changes nothing without opacity, and is the colour alone in a JPEG" do
      for color <- ["#ff000000", "transparent"] do
        operation = %Operations.Background{color: color, jpeg: :drop_opacity}

        assert_steps(
          filled(steps(), operation, :png),
          for(a <- [0, 128, 255], do: [255, 255, 255, a])
        )
      end

      operation = %Operations.Background{color: "#ff000000", jpeg: :drop_opacity}

      assert_steps(filled(steps(), operation, :jpeg), [
        [255, 0, 0],
        [255, 255, 255],
        [255, 255, 255]
      ])
    end

    test "leaves an opaque image as it is" do
      image = Image.new!(30, 10, color: [10, 20, 30])

      for format <- [:png, :jpeg], jpeg <- [:blend, :opaque, :drop_opacity] do
        operation = %Operations.Background{color: @half_red, jpeg: jpeg}
        assert_steps(filled(image, operation, format), List.duplicate([10, 20, 30], 3))
      end
    end

    test "works in every colourspace" do
      for colorspace <- [:bw, :grey16, :rgb16, :scrgb, :lab], format <- [:png, :jpeg] do
        operation = %Operations.Background{color: @half_red, jpeg: :drop_opacity}

        filled =
          steps()
          |> Image.to_colorspace!(colorspace)
          |> filled(operation, format)
          |> Image.to_colorspace!(:srgb)

        assert [red, green | _rest] = Image.get_pixel!(filled, 5, 5)
        assert_in_delta red, 255, 2, "#{colorspace} #{format}"
        assert_in_delta green, 0, 2, "#{colorspace} #{format}"
      end
    end

    test "is opaque in the padding of a JPEG only when asked" do
      pad = %Operations.Resize{width: 30, height: 30, fit: :pad, background: @half_red}
      opaque = %{pad | opaque_jpeg_padding?: true}
      image = Image.new!(30, 10, color: [10, 20, 30])

      assert_steps(filled(image, pad, :jpeg), List.duplicate([255, 0, 0, 128], 3))
      assert_steps(filled(image, opaque, :png), List.duplicate([255, 0, 0, 128], 3))
      assert_steps(filled(image, opaque, :jpeg), List.duplicate([255, 0, 0], 3))
    end

    test "shows the base through the fill of a layer" do
      layer = %Operations.Draw.Layer{source: :layer, background: @half_red}
      pipeline = %Pipeline{operations: [%Operations.Draw{layers: [layer]}]}
      base = Image.new!(30, 10, color: [0, 0, 255])
      resolve = fn _source -> {:ok, steps()} end

      assert {:ok, drawn} = Interpreter.execute(pipeline, base, resolve_layer_source: resolve)
      assert [128, 0, blue | _alpha] = Image.get_pixel!(drawn, 5, 5)
      assert_in_delta blue, 127, 1
    end
  end

  describe "Resize gravity with fit :cover and :crop" do
    # 40×10: red on the left half, green on the right.
    defp red_green do
      {:ok, image} =
        Image.compose(
          Image.new!(40, 10, color: [255, 0, 0]),
          Image.new!(20, 10, color: [0, 255, 0]),
          x: 20,
          y: 0
        )

      image
    end

    defp cropped(fit, gravity) do
      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Operations.Resize{width: 10, height: 10, fit: fit, gravity: gravity})

      {:ok, resized} = Interpreter.execute(pipeline, red_green())
      resized
    end

    for fit <- [:cover, :crop] do
      test "#{fit} keeps the side a compass gravity names" do
        assert Enum.take(Image.get_pixel!(cropped(unquote(fit), :west), 5, 5), 3) == [255, 0, 0]

        assert Enum.take(Image.get_pixel!(cropped(unquote(fit), :east), 5, 5), 3) == [0, 255, 0]

        assert Enum.take(Image.get_pixel!(cropped(unquote(fit), :north_west), 5, 5), 3) ==
                 [255, 0, 0]
      end

      test "#{fit} keeps the part a focal point names" do
        assert Enum.take(Image.get_pixel!(cropped(unquote(fit), {:xy, 0.0, 0.5}), 5, 5), 3) ==
                 [255, 0, 0]

        assert Enum.take(Image.get_pixel!(cropped(unquote(fit), {:xy, 1.0, 0.5}), 5, 5), 3) ==
                 [0, 255, 0]
      end

      test "#{fit} with a compass gravity returns the target box" do
        assert {10, 10, _bands} = Image.shape(cropped(unquote(fit), :west))
      end
    end

    test "a pixel focal point centres the crop on that pixel" do
      # Centred on x = 25 the crop spans 20..29, all green; read as a
      # fraction of the slack (25/40) it would start at 19, which is red.
      resized = cropped(:cover, {:pixel, 25, 5})

      assert Enum.take(Image.get_pixel!(resized, 0, 5), 3) == [0, 255, 0]

      assert Enum.take(Image.get_pixel!(resized, 9, 5), 3) == [0, 255, 0]
    end

    test "a pixel focal point is in source pixels, before the resize" do
      {:ok, double} = Image.resize(red_green(), 2.0, interpolate: :nearest)

      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Operations.Resize{
          width: 10,
          height: 10,
          fit: :cover,
          gravity: {:pixel, 24, 10}
        })

      # The 80×20 source is halved to 40×10, so x = 24 becomes x = 12 and
      # the crop spans 7..16, all red. Read as x = 24 of the halved image
      # it would span 19..28, ending in green.
      {:ok, resized} = Interpreter.execute(pipeline, double)

      assert {10, 10, _bands} = Image.shape(resized)

      assert Enum.take(Image.get_pixel!(resized, 0, 5), 3) == [255, 0, 0]

      assert Enum.take(Image.get_pixel!(resized, 9, 5), 3) == [255, 0, 0]
    end

    test "a pixel focal point centres an odd crop on it exactly, half a pixel up" do
      # 22 * (15 / 22) is 14.999999999999998: as a fraction the crop of 9
      # would start at 10, not at 15 - 4.5 = 10.5 rounded up.
      image = Image.Draw.rect!(Image.new!(22, 9), 11, 0, 1, 9, color: :white)

      for fit <- [:cover, :crop] do
        resize = %Operations.Resize{width: 9, height: 9, fit: fit, gravity: {:pixel, 15, 4}}
        {:ok, resized} = Interpreter.execute(Pipeline.append(Pipeline.new(), resize), image)
        assert {fit, Image.get_pixel!(resized, 0, 0)} == {fit, [255, 255, 255]}
      end
    end

    test "a pixel focal point outside the image is clamped to its edge" do
      assert Enum.take(Image.get_pixel!(cropped(:cover, {:pixel, 1000, 1000}), 9, 5), 3) ==
               [0, 255, 0]

      assert Enum.take(Image.get_pixel!(cropped(:cover, {:pixel, 0, 0}), 0, 5), 3) ==
               [255, 0, 0]
    end

    test "a relative focal point centres the crop on that point" do
      # Centred on 0.625 × 40 = 25 the crop spans 20..29, all green; as a
      # fraction of the slack (0.625 × 30 ≈ 19) it would start in red.
      resized = cropped(:cover, {:focal, 0.625, 0.5})

      assert Enum.take(Image.get_pixel!(resized, 0, 5), 3) == [0, 255, 0]
    end

    # Measured on ImageKit and Cloudflare (2026-12-12): the middle of an odd
    # margin rounds up.
    test "a centred crop with an odd margin starts at the later pixel" do
      stripes =
        Image.new!(40, 10, color: [0, 0, 0])
        |> Image.Draw.rect!(15, 0, 1, 10, color: :red)

      for fit <- [:cover, :crop, :extract], gravity <- [:center, :north, :south] do
        resize = %Operations.Resize{width: 11, height: 10, fit: fit, gravity: gravity}
        {:ok, cut} = Interpreter.execute(Pipeline.append(Pipeline.new(), resize), stripes)

        assert {fit, gravity, Image.get_pixel!(cut, 0, 5)} == {fit, gravity, [255, 0, 0]}
      end
    end

    # Covering 200×41 would scale 260×53 to 41 high, and cut a pixel off.
    test "a cover or crop by one side is that side alone, without a crop" do
      image =
        @landscape
        |> Image.open!()
        |> Image.thumbnail!("260x53", fit: :fill)

      for {fit, plain} <- [cover: :contain, crop: :scale_down],
          size <- [[width: 200], [height: 41]] do
        render = fn fit ->
          resize = struct!(Operations.Resize, [fit: fit] ++ size)
          {:ok, resized} = Interpreter.execute(Pipeline.append(Pipeline.new(), resize), image)
          {Image.shape(resized), Image.write!(resized, :memory, suffix: ".png")}
        end

        assert render.(fit) == render.(plain)
      end
    end

    test "a crop offset is the top-left corner in resized pixels, clamped" do
      assert Enum.take(Image.get_pixel!(cropped(:cover, {:crop_offset, 15, 0}), 4, 5), 3) ==
               [255, 0, 0]

      assert Enum.take(Image.get_pixel!(cropped(:cover, {:crop_offset, 15, 0}), 5, 5), 3) ==
               [0, 255, 0]

      assert Enum.take(Image.get_pixel!(cropped(:cover, {:crop_offset, 1000, 0}), 0, 5), 3) ==
               [0, 255, 0]
    end

    test "a crop centre is the centre in resized pixels, clamped" do
      # Centred on 20 the crop spans 15..24: red then green at column 5.
      assert Enum.take(Image.get_pixel!(cropped(:cover, {:crop_center, 20, 5}), 4, 5), 3) ==
               [255, 0, 0]

      assert Enum.take(Image.get_pixel!(cropped(:cover, {:crop_center, 20, 5}), 5, 5), 3) ==
               [0, 255, 0]

      assert Enum.take(Image.get_pixel!(cropped(:cover, {:crop_center, 0, 0}), 0, 5), 3) ==
               [255, 0, 0]
    end

    test "an ImageKit fo-custom x/y crop matches ImageKit's: the source centre gives fo-right" do
      # Measured on ImageKit: a 600×600 source with w-60,h-300 is resized to
      # 300×300, and x-300 is past the right edge, so the crop is the
      # same as fo-right.
      {:ok, source} = Image.new(600, 600, color: [0, 0, 0])
      {:ok, source} = Image.Draw.rect(source, 300, 0, 300, 600, color: [255, 255, 255])
      {:ok, source} = Image.Draw.rect(source, 540, 0, 60, 600, color: [255, 0, 0])

      render = fn options ->
        {:ok, pipeline} = Image.Plug.Provider.ImageKit.Options.parse(options)
        {:ok, image} = Interpreter.execute(pipeline, source)
        {:ok, bytes} = Image.write(image, :memory, suffix: ".png")
        bytes
      end

      assert render.("w-60,h-300,fo-custom,x-300,y-300") == render.("w-60,h-300,fo-right")
      refute render.("w-60,h-300,fo-custom,x-300,y-300") == render.("w-60,h-300,fo-custom")
    end

    # A 600×600 source in three 200-pixel bands: red, green and blue from
    # the top, with the left half of each band darker.
    # An 864x576 image whose red and green are its x and y, a byte at a time,
    # and whose blue holds the high bits of both.
    defp located do
      {:ok, x} = Vix.Vips.Operation.xyz(864, 576)
      {:ok, across} = Vix.Vips.Operation.extract_band(x, 0)
      {:ok, down} = Vix.Vips.Operation.extract_band(x, 1)
      {:ok, low_x} = Vix.Vips.Operation.boolean_const(across, :VIPS_OPERATION_BOOLEAN_AND, [255])
      {:ok, low_y} = Vix.Vips.Operation.boolean_const(down, :VIPS_OPERATION_BOOLEAN_AND, [255])
      {:ok, high_x} = Vix.Vips.Operation.linear(across, [1 / 256], [0.0])
      {:ok, high_y} = Vix.Vips.Operation.linear(down, [1 / 256], [0.0])
      {:ok, high_x} = Vix.Vips.Operation.round(high_x, :VIPS_OPERATION_ROUND_FLOOR)
      {:ok, high_y} = Vix.Vips.Operation.round(high_y, :VIPS_OPERATION_ROUND_FLOOR)
      {:ok, high_x} = Vix.Vips.Operation.linear(high_x, [16.0], [0.0])
      {:ok, high} = Vix.Vips.Operation.add(high_x, high_y)
      {:ok, joined} = Vix.Vips.Operation.bandjoin([low_x, low_y, high])
      {:ok, bytes} = Vix.Vips.Operation.cast(joined, :VIPS_FORMAT_UCHAR)
      Vix.Vips.Operation.copy!(bytes, interpretation: :VIPS_INTERPRETATION_sRGB)
    end

    # The size of a crop of `located/0` and where its corner was in the image.
    defp crop_box(options) do
      {:ok, pipeline} = Image.Plug.Provider.Cloudinary.Options.parse(options)
      {:ok, normalised} = Image.Plug.Pipeline.Normaliser.normalise(pipeline)
      {:ok, image} = Interpreter.execute(normalised, located())
      [red, green, blue] = Image.get_pixel!(image, 0, 0)

      {Image.width(image), Image.height(image), red + div(blue, 16) * 256,
       green + rem(blue, 16) * 256}
    end

    defp banded do
      source = Image.new!(600, 600, color: [0, 0, 0])

      [{0, [255, 0, 0]}, {200, [0, 255, 0]}, {400, [0, 0, 255]}]
      |> Enum.reduce(source, fn {top, color}, acc ->
        dark = Enum.map(color, &div(&1, 2))
        acc = Image.Draw.rect!(acc, 0, top, 300, 200, color: dark)
        Image.Draw.rect!(acc, 300, top, 300, 200, color: color)
      end)
    end

    defp imagekit(options, source) do
      {:ok, pipeline} = Image.Plug.Provider.ImageKit.Options.parse(options)
      {:ok, image} = Interpreter.execute(pipeline, source)
      image
    end

    defp rgb(image, x, y) do
      image
      |> Image.get_pixel!(x, y)
      |> Enum.take(3)
    end

    # Sizes measured on the live CDNs: Cloudinary's demo sample.jpg is
    # 864×576 and imgix's demo frog.jpg 2560×1920.
    defp provider_size(provider, options, {width, height}) do
      {:ok, parsed} = provider.parse(options)
      {:ok, pipeline} = Image.Plug.Pipeline.Normaliser.normalise(parsed)
      {:ok, image} = Interpreter.execute(pipeline, Image.new!(width, height))
      {Image.width(image), Image.height(image)}
    end

    test "Cloudinary c_crop cuts an unscaled region, c_lfill fills without enlarging" do
      cloudinary = Image.Plug.Provider.Cloudinary.Options

      assert provider_size(cloudinary, "w_300,h_60,c_crop", {864, 576}) == {300, 60}
      assert provider_size(cloudinary, "w_300,h_60,c_lfill", {864, 576}) == {300, 60}
      assert provider_size(cloudinary, "w_3000,h_600,c_lfill", {864, 576}) == {864, 576}
      assert provider_size(cloudinary, "w_3000,h_600,c_fill", {864, 576}) == {3000, 600}
    end

    test "Cloudinary with no c_ stretches to both dimensions and keeps the ratio for one" do
      cloudinary = Image.Plug.Provider.Cloudinary.Options

      assert provider_size(cloudinary, "w_300,h_60", {864, 576}) == {300, 60}
      assert provider_size(cloudinary, "w_300", {864, 576}) == {300, 200}
    end

    test "Cloudinary c_crop x_/y_ place the region's top-left corner in the original" do
      {:ok, pipeline} =
        Image.Plug.Provider.Cloudinary.Options.parse("w_100,h_100,c_crop,x_100,y_350")

      {:ok, image} = Interpreter.execute(pipeline, banded())

      assert rgb(image, 0, 0) == [0, 127, 0]
      assert rgb(image, 99, 99) == [0, 0, 127]
    end

    test "imgix fit=min crops to the aspect ratio without enlarging" do
      imgix = Image.Plug.Provider.Imgix.Options

      assert provider_size(imgix, "w=300&h=60&fit=min", {2560, 1920}) == {300, 60}
      assert provider_size(imgix, "w=3000&h=600&fit=min", {2560, 1920}) == {2560, 512}
    end

    # Sizes measured on the live CDNs: Cloudinary's sample.jpg (864×576)
    # and ImageKit's default-image.jpg (1000×1000).
    test "rotation in the resize's stage runs first, so the size refers to the rotated image" do
      cloudinary = Image.Plug.Provider.Cloudinary.Options
      image_kit = Image.Plug.Provider.ImageKit.Options

      assert provider_size(cloudinary, "w_300,a_45", {864, 576}) == {300, 300}
      assert provider_size(cloudinary, "w_300/a_45", {864, 576}) == {354, 354}
      assert provider_size(cloudinary, "w_300,h_200,c_fill,a_45", {864, 576}) == {300, 200}
      assert provider_size(cloudinary, "w_300,a_90", {864, 576}) == {300, 450}
      assert provider_size(image_kit, "rt-45", {1000, 1000}) == {1414, 1414}
      assert provider_size(image_kit, "w-300,rt-45", {1000, 1000}) == {300, 300}
      assert provider_size(image_kit, "w-300,h-200,rt-45", {1000, 1000}) == {300, 200}
    end

    test "Cloudflare rotates before resizing: width and height refer to the rotated image" do
      cloudflare = Image.Plug.Provider.Cloudflare.Options

      assert provider_size(cloudflare, "width=300,height=200,fit=cover,rotate=90", {864, 576}) ==
               {300, 200}

      assert provider_size(cloudflare, "width=300,rotate=90", {864, 576}) == {300, 450}
    end

    test "imgix rot keeps the frame and zooms so no corner shows" do
      imgix = Image.Plug.Provider.Imgix.Options

      assert provider_size(imgix, "w=300&rot=45", {2560, 1920}) == {300, 225}
      assert provider_size(imgix, "w=300&rot=90", {2560, 1920}) == {300, 225}

      {:ok, pipeline} = imgix.parse("rot=30")
      {:ok, image} = Interpreter.execute(pipeline, Image.new!(400, 300, color: :red))
      refute Image.has_alpha?(image)
      assert rgb(image, 0, 0) == [255, 0, 0]
    end

    test "an angle that is not a quarter turn leaves transparent corners" do
      {:ok, pipeline} = Image.Plug.Provider.Cloudinary.Options.parse("a_45")
      {:ok, image} = Interpreter.execute(pipeline, Image.new!(100, 100, color: :red))

      assert Image.has_alpha?(image)
      assert {Image.width(image), Image.height(image)} == {141, 141}
      assert Image.get_pixel!(image, 0, 0) == [0, 0, 0, 0]
    end

    # A 100×60 red image in a 200×300 border of `border` colour.
    defp bordered(border) do
      {:ok, image} =
        Image.embed(Image.new!(100, 60, color: [200, 30, 30]), 200, 300, background: border)

      image
    end

    defp trimmed_size(provider, options, image) do
      {:ok, parsed} = provider.parse(options)
      {:ok, pipeline} = Image.Plug.Pipeline.Normaliser.normalise(parsed)
      {:ok, trimmed} = Interpreter.execute(pipeline, image)
      {Image.width(trimmed), Image.height(trimmed)}
    end

    defp trimmed_height(provider, options, image) do
      provider
      |> trimmed_size(options, image)
      |> elem(1)
    end

    # The tolerances measured on live Cloudinary against a white override:
    # a border 15, 63 or 127 below white on each channel is trimmed from
    # tolerance 10, 30 and 50, and kept at 5, 20 and 30.
    test "Cloudinary e_trim trims a border within tolerance × 2.55 of the colour" do
      cloudinary = Image.Plug.Provider.Cloudinary.Options

      for {grey, kept_at, trimmed_at} <- [{240, 5, 10}, {192, 20, 30}, {128, 30, 50}] do
        image = bordered([grey, grey, grey])
        assert trimmed_height(cloudinary, "e_trim:#{kept_at}:white", image) == 300
        assert trimmed_height(cloudinary, "e_trim:#{trimmed_at}:white", image) == 60
      end

      assert trimmed_height(cloudinary, "e_trim", bordered([0, 0, 255])) == 60
    end

    # Measured on live ImageKit with a 15-grey ring inside a white one:
    # t-true and t-10 trim only the white ring (200×100), t-20 both (100×100).
    test "ImageKit t- trims a border within the given per-channel difference" do
      image_kit = Image.Plug.Provider.ImageKit.Options

      {:ok, inner} =
        Image.embed(Image.new!(100, 100, color: [200, 30, 30]), 200, 100,
          background: [240, 240, 240]
        )

      {:ok, nested} = Image.embed(inner, 200, 200, background: [255, 255, 255])

      assert trimmed_size(image_kit, "t-true", nested) == {200, 100}
      assert trimmed_size(image_kit, "t-10", nested) == {200, 100}
      assert trimmed_size(image_kit, "t-20", nested) == {100, 100}
    end

    # Canvas and content sizes measured on live Cloudinary (sample.jpg,
    # 864×576) and imgix (frog.jpg, 2560×1920).
    defp padded_size(provider, options, {width, height}) do
      {:ok, parsed} = provider.parse(options)
      {:ok, pipeline} = Image.Plug.Pipeline.Normaliser.normalise(parsed)
      {:ok, image} = Interpreter.execute(pipeline, Image.new!(width, height, color: :green))

      # The padding is whatever colour the corner holds.
      flattened = Image.flatten!(image, background: :white)
      corner = Image.get_pixel!(flattened, 0, 0)
      # An unpadded image is all content: nothing to trim.
      content =
        case Image.trim(flattened, background: corner, threshold: 40) do
          {:ok, trimmed} -> trimmed
          {:error, %Image.Error{reason: :nothing_to_trim}} -> flattened
        end

      {{Image.width(image), Image.height(image)}, {Image.width(content), Image.height(content)}}
    end

    # Measured on imgix's `bridge.jpg` (3000×2000), 2026-12-11: fit=clamp
    # is the fit=clip result centred in the box, a half pixel rounding
    # down and right, with its edge pixels repeated into the rest.
    test "imgix fit=clamp fits the image and repeats its edges into the box" do
      imgix = Image.Plug.Provider.Imgix.Options
      {:ok, rows} = Vix.Vips.Operation.xyz(3000, 2000)
      {:ok, gradient} = Vix.Vips.Operation.extract_band(rows, 1)
      {:ok, gradient} = Vix.Vips.Operation.linear(gradient, [255 / 2000], [0.0])
      {:ok, gradient} = Vix.Vips.Operation.cast(gradient, :VIPS_FORMAT_UCHAR)
      {:ok, source} = Vix.Vips.Operation.bandjoin([gradient, gradient, gradient])

      render = fn options ->
        {:ok, parsed} = imgix.parse(options)
        {:ok, pipeline} = Image.Plug.Pipeline.Normaliser.normalise(parsed)
        {:ok, rendered} = Interpreter.execute(pipeline, source)
        rendered
      end

      expected = fn width, height, {box_width, box_height}, {x, y} ->
        {:ok, fitted} = Image.thumbnail(source, width, height: height)

        {:ok, extended} =
          Image.embed(fitted, box_width, box_height, x: x, y: y, extend_mode: :copy)

        extended
      end

      for {options, fitted, box, offset} <- [
            {"w=1200&h=1000&fit=clamp", {1200, 800}, {1200, 1000}, {0, 100}},
            {"w=1500&h=500&fit=clamp", {750, 500}, {1500, 500}, {375, 0}},
            {"w=4000&h=3000&fit=clamp", {4000, 2667}, {4000, 3000}, {0, 167}},
            {"w=1200&h=1000&fit=clamp&crop=top,left&bg=FF0000", {1200, 800}, {1200, 1000},
             {0, 100}}
          ] do
        rendered = render.(options)
        {width, height} = fitted
        assert {Image.width(rendered), Image.height(rendered)} == box
        assert Image.get_pixel!(rendered, 5, 0) == Image.get_pixel!(rendered, 5, elem(offset, 1))

        difference =
          rendered
          |> Vix.Vips.Operation.subtract!(expected.(width, height, box, offset))
          |> Vix.Vips.Operation.abs!()
          |> Vix.Vips.Operation.max!()
          |> elem(0)

        assert {options, difference} == {options, 0.0}
      end

      rendered = render.("w=600&fit=clamp")
      assert {Image.width(rendered), Image.height(rendered)} == {600, 400}
    end

    # Measured on ImageKit's demo `default-image.jpg` (1000×1000), 2026-12-11.
    test "ImageKit chained transformations apply each stage to the result of the last" do
      image_kit = Image.Plug.Provider.ImageKit.Options
      image = Image.new!(1000, 1000, color: :blue)

      render = fn options ->
        {:ok, parsed} = image_kit.parse(options)
        {:ok, pipeline} = Image.Plug.Pipeline.Normaliser.normalise(parsed)
        {:ok, rendered} = Interpreter.execute(pipeline, image)
        {{Image.width(rendered), Image.height(rendered)}, Image.get_pixel!(rendered, 1, 1)}
      end

      blue = [0, 0, 255]

      for {options, result} <- [
            {"w-400,h-200,cm-extract:w-200", {{200, 100}, blue}},
            {"w-400,h-200,cm-extract:rt-90", {{200, 400}, blue}},
            {"w-400,h-200,cm-extract,rt-90", {{400, 200}, blue}},
            {"w-400,h-200,cm-extract:w-300,h-300,cm-pad_resize,bg-FF0000",
             {{300, 300}, [255, 0, 0]}},
            {"w-400,h-200,cm-extract:h-100:w-400", {{400, 200}, blue}},
            {"w-100:w-400", {{400, 400}, blue}}
          ] do
        assert {options, render.(options)} == {options, result}
      end
    end

    # Measured on Cloudinary's demo `sample` (864×576), 2026-12-11.
    test "Cloudinary chained transformations apply each stage to the result of the last" do
      cloudinary = Image.Plug.Provider.Cloudinary.Options
      image = Image.new!(864, 576, color: :blue)

      render = fn options ->
        {:ok, parsed} = cloudinary.parse(options)
        {:ok, pipeline} = Image.Plug.Pipeline.Normaliser.normalise(parsed)
        {:ok, rendered} = Interpreter.execute(pipeline, image)
        {Image.width(rendered), Image.height(rendered)}
      end

      for {options, size} <- [
            {"c_crop,w_400,h_400/c_scale,w_200", {200, 200}},
            {"c_scale,w_100/c_scale,w_400", {400, 268}},
            {"c_fill,w_300,h_300/c_scale,w_600", {600, 600}},
            {"c_scale,w_200/c_pad,w_300,h_300,b_red", {300, 300}},
            {"w_200,a_90", {200, 300}},
            {"a_90/w_200", {200, 300}},
            {"w_200/a_90", {133, 200}},
            {"w_300,h_300,c_crop,g_center/w_300,h_300,c_mpad", {300, 300}},
            {"w_200/e_blur:300/c_pad,w_300,h_300", {300, 300}}
          ] do
        assert {options, render.(options)} == {options, size}
      end

      {:ok, parsed} = cloudinary.parse("c_scale,w_200/c_pad,w_300,h_300,b_red")
      {:ok, pipeline} = Image.Plug.Pipeline.Normaliser.normalise(parsed)
      {:ok, padded} = Interpreter.execute(pipeline, image)
      assert Image.get_pixel!(padded, 1, 1) == [255, 0, 0]
      assert Image.get_pixel!(padded, 150, 150) == [0, 0, 255]
    end

    # Measured on the live CDNs (2026-12-11): the corner pixel of a
    # 600×600 image padded to 1200×1000.
    test "padding takes each CDN's background colour and default" do
      image = Image.new!(600, 600, color: :blue)

      corner = fn provider, options ->
        {:ok, parsed} = provider.parse(options)
        {:ok, pipeline} = Image.Plug.Pipeline.Normaliser.normalise(parsed)
        {:ok, padded} = Interpreter.execute(pipeline, image)
        {{Image.width(padded), Image.height(padded)}, Image.get_pixel!(padded, 2, 2)}
      end

      cloudflare = Image.Plug.Provider.Cloudflare.Options
      cloudinary = Image.Plug.Provider.Cloudinary.Options
      image_kit = Image.Plug.Provider.ImageKit.Options
      imgix = Image.Plug.Provider.Imgix.Options
      box = {1200, 1000}

      assert corner.(cloudflare, "width=1200,height=1000,fit=pad,background=red") ==
               {box, [255, 0, 0]}

      assert corner.(cloudflare, "width=1200,height=1000,fit=pad") == {box, [255, 255, 255]}

      assert corner.(cloudinary, "w_1200,h_1000,c_pad,b_red") == {box, [255, 0, 0]}
      assert corner.(cloudinary, "w_1200,h_1000,c_mpad,b_rgb:FF0000") == {box, [255, 0, 0]}
      assert corner.(cloudinary, "w_1200,h_1000,c_pad") == {box, [0, 0, 0, 0]}

      assert corner.(image_kit, "w-1200,h-1000,cm-pad_resize,bg-FF0000") == {box, [255, 0, 0]}

      assert corner.(image_kit, "w-1200,h-1000,cm-pad_resize,bg-FF000050") ==
               {box, [255, 0, 0, 128]}

      assert corner.(image_kit, "w-1200,h-1000,cm-pad_resize") == {box, [255, 255, 255]}

      # On an image with transparency ImageKit's default is transparent.
      clear = Image.new!(600, 600, color: [0, 0, 255, 255])
      {:ok, pipeline} = image_kit.parse("w-1200,h-1000,cm-pad_resize")
      {:ok, padded} = Interpreter.execute(pipeline, clear)
      assert Image.get_pixel!(padded, 2, 2) == [0, 0, 0, 0]

      assert corner.(imgix, "w=1200&h=1000&fit=fill&bg=FF0000") == {box, [255, 0, 0]}
      assert corner.(imgix, "w=1200&h=1000&fit=fill&bg=80FF0000") == {box, [255, 0, 0, 128]}

      assert corner.(imgix, "w=1200&h=1000&fit=fill&bg=FF0000&fill-color=00FF00") ==
               {box, [0, 255, 0]}

      assert corner.(imgix, "w=1200&h=1000&fit=fill&fill=solid") == {box, [0, 0, 0, 0]}

      # Without a colour imgix does not pad: fill is clip and fillmax is max.
      assert corner.(imgix, "w=1200&h=1000&fit=fill") == {{1000, 1000}, [0, 0, 255]}
      assert corner.(imgix, "w=1200&h=1000&fit=fillmax") == {{600, 600}, [0, 0, 255]}
    end

    test "Cloudinary c_mfit enlarges to fit only an image smaller than the box" do
      cloudinary = Image.Plug.Provider.Cloudinary.Options

      for {box, size} <- [
            {"w_2000,h_1500", {2000, 1333}},
            {"w_400,h_300", {864, 576}},
            {"w_1000,h_300", {864, 576}},
            {"w_400,h_1000", {864, 576}}
          ] do
        assert {^size, ^size} = padded_size(cloudinary, box <> ",c_mfit", {864, 576})
      end
    end

    test "Cloudinary c_lpad and imgix fillmax pad without enlarging" do
      cloudinary = Image.Plug.Provider.Cloudinary.Options
      imgix = Image.Plug.Provider.Imgix.Options

      for {box, canvas, content} <- [
            {"w_2000,h_1500", {2000, 1500}, {864, 576}},
            {"w_400,h_300", {400, 300}, {400, 267}},
            {"w_1000,h_300", {1000, 300}, {450, 300}},
            {"w_400,h_1000", {400, 1000}, {400, 267}}
          ] do
        assert padded_size(cloudinary, box <> ",c_lpad", {864, 576}) == {canvas, content}
      end

      for {box, canvas, content} <- [
            {"w=4000&h=3000", {4000, 3000}, {2560, 1920}},
            {"w=400&h=300", {400, 300}, {400, 300}},
            {"w=3000&h=500", {3000, 500}, {667, 500}},
            {"w=400&h=3000", {400, 3000}, {400, 300}}
          ] do
        assert padded_size(imgix, box <> "&fit=fillmax&bg=FF0000", {2560, 1920}) ==
                 {canvas, content}
      end
    end

    # Measured on live ImageKit: medium_cafe_B1iTdD0C.jpg (600×600).
    test "ImageKit cm-pad_extract never scales: pads where smaller, cuts where larger" do
      image_kit = Image.Plug.Provider.ImageKit.Options

      for {box, canvas, content} <- [
            {"w-1200,h-1000", {1200, 1000}, {600, 600}},
            {"w-1200,h-300", {1200, 300}, {600, 300}},
            {"w-300,h-1000", {300, 1000}, {300, 600}},
            {"w-300,h-200", {300, 200}, {300, 200}},
            {"w-700,x-10", {700, 700}, {700, 700}},
            {"h-300,fo-left", {300, 300}, {300, 300}}
          ] do
        assert padded_size(image_kit, box <> ",cm-pad_extract", {600, 600}) == {canvas, content}
      end
    end

    test "Cloudinary c_mpad never scales, growing the canvas to hold the image" do
      cloudinary = Image.Plug.Provider.Cloudinary.Options

      for {box, canvas} <- [
            {"w_2000,h_1500", {2000, 1500}},
            {"w_400,h_300", {864, 576}},
            {"w_1000,h_300", {1000, 576}},
            {"w_400,h_1000", {864, 1000}}
          ] do
        assert padded_size(cloudinary, box <> ",c_mpad", {864, 576}) == {canvas, {864, 576}}
      end
    end

    # The red padding in whole rows and columns: top, bottom, left and right.
    defp padding(provider, options, {width, height}) do
      {:ok, parsed} = provider.parse(options)
      {:ok, pipeline} = Image.Plug.Pipeline.Normaliser.normalise(parsed)
      {:ok, image} = Interpreter.execute(pipeline, Image.new!(width, height, color: :green))
      {canvas_width, canvas_height, _bands} = Image.shape(image)

      case Image.find_trim(image, background: [255, 0, 0], threshold: 40) do
        {:ok, {left, top, content_width, content_height}} ->
          {top, canvas_height - top - content_height, left, canvas_width - left - content_width}

        {:error, _nothing_to_trim} ->
          {0, 0, 0, 0}
      end
    end

    # Measured on live Cloudinary with its sample.jpg (864x576), 2026-12-12.
    test "Cloudinary g_, x_ and y_ place the image in the padding, and clip it there" do
      cloudinary = Image.Plug.Provider.Cloudinary.Options

      for {options, expected} <- [
            {"c_pad,w_300,h_273", {37, 36, 0, 0}},
            {"c_pad,w_223,h_100", {0, 0, 37, 36}},
            {"c_pad,w_300,h_273,g_north", {0, 73, 0, 0}},
            {"c_pad,w_300,h_273,g_south_east", {73, 0, 0, 0}},
            {"c_pad,w_223,h_100,g_south_east", {0, 0, 73, 0}},
            {"c_pad,w_300,h_273,x_7,y_5", {42, 31, 7, 0}},
            {"c_pad,w_300,h_273,g_center,x_-7,y_-5", {32, 41, 0, 7}},
            {"c_pad,w_300,h_273,g_north,y_-20", {0, 93, 0, 0}},
            {"c_pad,w_300,h_273,g_south,y_-30", {103, 0, 0, 0}},
            {"c_pad,w_300,h_273,g_north,y_10,dpr_2.0", {10, 136, 0, 0}},
            {"c_pad,w_300,g_north,y_20", {20, 0, 0, 0}},
            {"c_pad,w_0.5,h_0.9,x_0.1,y_0.1", {173, 57, 86, 0}},
            {"c_lpad,w_1001,h_701,g_north_west,x_15,y_10", {10, 115, 15, 122}},
            {"c_mpad,w_500,h_701,g_south_east,x_15,y_10", {115, 10, 0, 15}},
            {"c_mpad,w_300,h_273,x_15,y_10", {10, 0, 15, 0}}
          ] do
        actual = padding(cloudinary, options <> ",b_rgb:ff0000", {864, 576})
        assert {options, actual} == {options, expected}
      end
    end

    # Measured on live Cloudinary with its sample.jpg (864x576), 2026-12-13. Each
    # is the size of the box and the corner of it in the image.
    test "Cloudinary c_crop places, caps and cuts its box as the live CDN does" do
      for {options, expected} <- [
            {"w_300,h_200", {300, 200, 282, 188}},
            {"w_300,h_200,x_10,y_20", {300, 200, 10, 20}},
            {"w_300,h_200,g_north,x_10,y_20", {300, 200, 292, 20}},
            {"w_300,h_200,g_north_east,x_10,y_20", {300, 200, 554, 20}},
            {"w_300,h_200,g_west,x_10,y_20", {300, 200, 10, 208}},
            {"w_300,h_200,g_east,y_100", {300, 200, 564, 288}},
            {"w_300,h_200,g_south_west,x_10,y_20", {300, 200, 10, 356}},
            {"w_300,h_200,g_south_east,x_100", {300, 200, 464, 376}},
            {"w_300,h_200,x_-10,y_-20", {290, 180, 0, 0}},
            {"w_300,h_200,g_south_east,x_10,y_-20", {300, 180, 10, 0}},
            {"w_300,h_200,g_center,x_-10", {290, 200, 0, 0}},
            {"w_300,h_200,x_800", {64, 200, 800, 0}},
            {"w_300,h_200,x_700,y_500", {164, 76, 700, 500}},
            {"w_300,h_200,g_center,x_500", {82, 200, 782, 188}},
            {"w_300,h_200,g_south_east,x_600", {264, 200, 0, 376}},
            {"w_800,h_200,g_center,x_100", {714, 200, 150, 188}},
            {"w_800,h_200,g_east,x_100", {764, 200, 0, 188}},
            {"w_300,h_500,g_center,y_100", {300, 426, 282, 150}},
            {"w_1000,h_300,x_10", {854, 300, 10, 0}},
            {"w_301,h_201,g_south_east", {301, 201, 563, 375}},
            {"w_300", {300, 200, 282, 188}},
            {"w_299", {299, 199, 283, 189}},
            {"h_199", {299, 199, 283, 189}},
            {"g_east,w_300", {300, 200, 564, 188}},
            {"g_south,h_200,x_10,y_10", {300, 200, 292, 366}},
            {"w_300,h_200,x_10,y_10,dpr_2", {600, 400, 10, 10}},
            {"w_300,h_200,x_0.1,y_0.2", {778, 461, 86, 115}},
            {"w_300,h_200,g_north,x_0.1,y_0.2", {735, 461, 129, 115}},
            {"w_300,h_200,g_west,x_0.1,y_0.2", {778, 403, 86, 173}},
            {"w_300,h_200,g_south_east,x_0.1,y_0.2", {778, 461, 0, 0}},
            {"w_300,h_200,x_0.0", {864, 576, 0, 0}},
            {"w_300,y_0.1", {864, 518, 0, 58}},
            {"w_0.5,h_300", {432, 576, 216, 0}},
            {"w_0.5,x_0.6", {346, 288, 518, 0}},
            {"w_0.5,h_0.5,x_0.6,y_0.6", {346, 230, 518, 346}},
            {"w_0.5,h_0.5,g_north,x_0.15", {432, 288, 346, 0}},
            {"w_0.5,h_0.5,x_0.119", {432, 288, 95, 0}},
            {"w_0.5,h_0.5,x_0.005", {432, 288, 0, 0}},
            {"w_1,h_1,x_0.5", {432, 576, 432, 0}},
            {"w_0.5,h_0.5,x_0.1,y_0.1,dpr_2", {778, 518, 86, 58}},
            {"w_0.5,h_0.5,g_east,x_0.1,dpr_1.5", {648, 432, 130, 72}},
            {"w_300,h_200,x_-0.1", {864, 576, 0, 0}},
            {"w_0.0,h_0.5", {1, 288, 432, 144}},
            {"w_300,h_200,g_xy_center", {300, 200, 0, 0}},
            {"w_300,h_200,g_xy_center,x_400,y_300", {300, 200, 250, 200}}
          ] do
        assert {options, crop_box("c_crop," <> options)} == {options, expected}
      end
    end

    # The image has no face, so each takes the gravity Cloudinary falls back
    # to, as measured on the live CDN (2026-12-13).
    test "Cloudinary c_crop with g_face takes its fallback where there is no face" do
      for {options, expected} <- [
            {"w_300,h_200,g_face", {300, 200, 282, 0}},
            {"w_300,h_200,g_faces", {300, 200, 282, 0}},
            {"w_300,h_200,g_face,x_400,y_300", {300, 200, 282, 0}},
            {"w_300,h_200,g_face:", {300, 200, 282, 0}},
            {"w_300,h_200,g_face:center", {300, 200, 282, 188}},
            {"w_300,h_200,g_faces:center", {300, 200, 282, 188}},
            {"w_300,h_200,g_face:center:north", {300, 200, 282, 0}},
            {"w_300,h_200,g_face:north:center", {300, 200, 282, 0}},
            {"w_300,h_200,g_face:xy_center", {300, 200, 0, 0}},
            {"w_300,h_200,g_face:xy_center,x_400,y_300", {300, 200, 250, 200}}
          ] do
        assert {options, crop_box("c_crop," <> options)} == {options, expected}
      end
    end

    # Each of these is a 400 on the live CDN.
    test "Cloudinary c_crop refuses a box that is not in the image" do
      for options <- [
            "w_300,h_200,x_864",
            "w_300,h_200,x_900",
            "w_300,h_200,x_1.0",
            "w_0.5,h_0.5,x_86,y_0",
            "w_0.5,h_300,y_10",
            "w_0.2,h_0.2,x_1,y_0",
            "w_0.0,x_10"
          ] do
        {:ok, pipeline} = Image.Plug.Provider.Cloudinary.Options.parse("c_crop," <> options)

        result = Interpreter.execute(pipeline, located())
        assert {^options, {:error, %Error{tag: :invalid_option}}} = {options, result}
      end
    end

    test "a face gravity with no face found is sized as its fallback gravity" do
      image = Image.open!(@landscape)

      for fit <- [:cover, :extract, :aspect_crop, :pad_extract],
          fallback <- [:north, :south_east, :center, {:focal, 0.2, 0.8}] do
        resize = %Operations.Resize{fit: fit, width: 200, height: 120}
        face = %{resize | gravity: :face, face_fallback: fallback}

        {:ok, by_face} = Interpreter.execute(%Pipeline{operations: [face]}, image)

        {:ok, by_fallback} =
          Interpreter.execute(%Pipeline{operations: [%{resize | gravity: fallback}]}, image)

        assert {fit, fallback, Image.shape(by_face)} == {fit, fallback, Image.shape(by_fallback)}

        {:ok, difference, _image} = Image.compare(by_face, by_fallback)
        assert {fit, fallback, difference} == {fit, fallback, 0.0}
      end
    end

    test "an :auto box cut without scaling is the region Image.smart_crop/3 picks" do
      image = Image.open!(@landscape)

      for {fit, width, height} <- [
            {:extract, 200, 120},
            {:pad_extract, 200, 120},
            {:aspect_crop, 4000, 1000}
          ] do
        resize = %Operations.Resize{fit: fit, width: width, height: height}

        {:ok, auto} =
          Interpreter.execute(%Pipeline{operations: [%{resize | gravity: :auto}]}, image)

        {:ok, centred} = Interpreter.execute(%Pipeline{operations: [resize]}, image)
        {box_width, box_height, _bands} = Image.shape(auto)
        {:ok, expected} = Image.smart_crop(image, box_width, box_height)

        {:ok, from_smart_crop, _image} = Image.compare(auto, expected)
        {:ok, from_centre, _image} = Image.compare(auto, centred)

        assert {fit, Image.shape(auto)} == {fit, Image.shape(centred)}
        assert {fit, from_smart_crop} == {fit, 0.0}
        assert {fit, from_centre > 0.0} == {fit, true}
      end
    end

    test "a fit that keeps the whole image does not crop by its gravity" do
      for fit <- [:pad, :pad_scale_down, :pad_unscaled, :pad_extend],
          gravity <- [:face, :auto, :north, {:pixel, 5, 5}, {:crop_offset, 900, 900}] do
        resize = %Operations.Resize{width: 300, height: 273, fit: fit}
        image = Image.open!(@portrait)

        assert {:ok, centred} = Interpreter.execute(%Pipeline{operations: [resize]}, image)

        assert {:ok, placed} =
                 Interpreter.execute(%Pipeline{operations: [%{resize | gravity: gravity}]}, image)

        assert Image.shape(placed) == Image.shape(centred)
        assert {:ok, +0.0, _difference} = Image.compare(placed, centred, metric: :ae)
      end
    end

    test "an image moved out of its box leaves the padding alone" do
      cloudinary = Image.Plug.Provider.Cloudinary.Options

      for offset <- ["g_north,y_300", "y_-999999999", "x_999999999,y_999999999"] do
        {:ok, pipeline} = cloudinary.parse("c_pad,w_300,h_273,b_rgb:ff0000," <> offset)
        {:ok, image} = Interpreter.execute(pipeline, Image.new!(864, 576, color: :green))

        assert {300, 273, 3} = Image.shape(image)
        assert Image.average!(image) == [255, 0, 0]
      end
    end

    # Measured on live ImageKit with medium_cafe_B1iTdD0C.jpg (600x600),
    # 2026-12-12.
    test "ImageKit fo- places the image in the padding of cm-pad_resize" do
      image_kit = Image.Plug.Provider.ImageKit.Options

      for {options, expected} <- [
            {"w-100,h-223", {61, 62, 0, 0}},
            {"w-223,h-100", {0, 0, 61, 62}},
            {"w-100,h-223,fo-top", {0, 123, 0, 0}},
            {"w-100,h-223,fo-bottom_left", {123, 0, 0, 0}},
            {"w-100,h-223,fo-left", {61, 62, 0, 0}},
            {"w-223,h-100,fo-left,x-10", {0, 0, 0, 123}},
            {"w-223,h-100,fo-right,dpr-2", {0, 0, 246, 0}}
          ] do
        actual = padding(image_kit, options <> ",cm-pad_resize,bg-FF0000", {600, 600})
        assert {options, actual} == {options, expected}
      end
    end

    test "ImageKit cm-pad_extract cuts where it is told to, and short at an edge" do
      image_kit = Image.Plug.Provider.ImageKit.Options

      for {options, expected} <- [
            {"w-700,h-673", {36, 37, 50, 50}},
            {"w-700,h-673,fo-left", {36, 37, 50, 50}},
            {"w-700,h-673,x-10,y-5", {39, 39, 55, 55}},
            {"w-673,h-400,x-10", {0, 0, 41, 42}},
            {"w-673,h-400,x-300,y-400", {100, 100, 186, 187}},
            {"w-400,h-300,xc-550,yc-300", {0, 0, 75, 75}},
            {"w-400,h-300,xc-500", {0, 0, 50, 50}},
            {"w-400,h-300,x-580,y-580", {140, 140, 190, 190}}
          ] do
        actual = padding(image_kit, options <> ",cm-pad_extract,bg-FF0000", {600, 600})
        assert {options, actual} == {options, expected}
      end
    end

    test "ImageKit fo- and x-/y- choose the section that cm-pad_extract cuts" do
      image =
        Image.new!(600, 600, color: :green)
        |> Image.Draw.rect!(0, 0, 300, 600, color: :blue)

      for {options, color} <- [
            {"fo-left", [0, 0, 255]},
            {"fo-right", [0, 128, 0]},
            {"x-0", [0, 0, 255]},
            {"x-300,y-0", [0, 128, 0]},
            {"xc-150,yc-300", [0, 0, 255]}
          ] do
        {:ok, pipeline} =
          Image.Plug.Provider.ImageKit.Options.parse("w-300,h-700,cm-pad_extract," <> options)

        {:ok, cut} = Interpreter.execute(pipeline, image)
        assert {options, Image.get_pixel!(cut, 150, 350)} == {options, color}
      end
    end

    # Measured on live imgix: kingfisher.jpg (4136x2757) and bluehat.jpg
    # (3621x3076), 2026-12-12.
    test "imgix rounds a padded image up, with a spare row above and a spare column right" do
      imgix = Image.Plug.Provider.Imgix.Options
      kingfisher = {4136, 2757}

      for {options, source, expected} <- [
            {"w=300&h=291", kingfisher, {46, 45, 0, 0}},
            {"w=302&h=290", kingfisher, {44, 44, 0, 0}},
            {"w=220&h=100", kingfisher, {0, 0, 34, 35}},
            {"w=221&h=100", kingfisher, {0, 0, 35, 35}},
            {"w=301&h=290&crop=top", kingfisher, {45, 44, 0, 0}},
            {"w=223&h=100", {3621, 3076}, {0, 0, 52, 53}}
          ] do
        actual = padding(imgix, options <> "&fit=fillmax&bg=FF0000", source)
        assert {options, actual} == {options, expected}
      end
    end

    test "imgix rot turns the image and not its padding" do
      imgix = Image.Plug.Provider.Imgix.Options

      for rotation <- ["90", "30"], fit <- ["fill", "fillmax"] do
        options = "w=301&h=290&bg=FF0000&rot=#{rotation}&fit=#{fit}"
        assert {options, padding(imgix, options, {4136, 2757})} == {options, {45, 44, 0, 0}}
      end
    end

    # Cloudflare documents that pad never enlarges; the live CDN enlarges it
    # to fill the box (measured 2026-12-13).
    test "Cloudflare scale-up never shrinks and pad enlarges, as the live CDN does" do
      cloudflare = Image.Plug.Provider.Cloudflare.Options

      assert padded_size(cloudflare, "width=2000,height=1500,fit=scale-up", {864, 576}) ==
               {{2000, 1333}, {2000, 1333}}

      assert padded_size(cloudflare, "width=400,height=300,fit=scale-up", {864, 576}) ==
               {{864, 576}, {864, 576}}

      assert padded_size(cloudflare, "width=2000,height=1500,fit=pad", {864, 576}) ==
               {{2000, 1500}, {2000, 1333}}
    end

    # A 300×100 image stored with EXIF orientation 6 (a quarter turn
    # clockwise to view), as a phone writes a portrait photo.
    defp exif_rotated do
      {:ok, oriented} = Image.set_orientation(Image.new!(300, 100, color: :red), 6)
      {:ok, binary} = Image.write(oriented, :memory, suffix: ".jpg")
      {:ok, image} = Image.from_binary(binary)
      image
    end

    defp oriented_size(provider, options) do
      {:ok, parsed} = provider.parse(options)
      {:ok, pipeline} = Image.Plug.Pipeline.Normaliser.normalise(parsed)
      {:ok, image} = Interpreter.execute(pipeline, exif_rotated())
      {Image.width(image), Image.height(image)}
    end

    test "an image is turned upright from its EXIF orientation before any operation" do
      cloudflare = Image.Plug.Provider.Cloudflare.Options

      assert oriented_size(cloudflare, "blur=5") == {100, 300}
      assert oriented_size(cloudflare, "width=50") == {50, 150}
      assert oriented_size(cloudflare, "width=50,height=50,fit=cover") == {50, 50}

      # Turned upright, the image carries no rotation to apply again.
      {:ok, image} = Interpreter.execute(Pipeline.new(), exif_rotated())

      refute match?(
               {:ok, orientation} when orientation in 2..8,
               Vix.Vips.Image.header_value(image, "orientation")
             )
    end

    test "Cloudinary a_ignore and imgix orient override the EXIF orientation" do
      cloudinary = Image.Plug.Provider.Cloudinary.Options
      imgix = Image.Plug.Provider.Imgix.Options

      assert oriented_size(cloudinary, "w_50") == {50, 150}
      assert oriented_size(cloudinary, "w_50,a_ignore") == {50, 17}
      assert oriented_size(imgix, "w=50&orient=1") == {50, 17}
      assert oriented_size(imgix, "w=50&orient=3") == {50, 17}
      assert oriented_size(imgix, "w=50&orient=8") == {50, 150}
    end

    # Inferring the missing side rounds it (666 × 0.4 = 266.4 → 266), and
    # fitting the rounded box made the height bind: 399×266.
    test "a box with one side given is fitted by that side exactly" do
      image = Image.new!(1000, 666, color: :red)

      for {provider, options, expected} <- [
            {Image.Plug.Provider.Cloudflare.Options, "width=400", {400, 266}},
            {Image.Plug.Provider.Cloudflare.Options, "width=400,fit=contain", {400, 266}},
            {Image.Plug.Provider.Cloudflare.Options, "width=400,fit=pad", {400, 266}},
            {Image.Plug.Provider.Cloudflare.Options, "height=266", {399, 266}},
            {Image.Plug.Provider.Imgix.Options, "w=400", {400, 266}},
            {Image.Plug.Provider.Imgix.Options, "w=400&fit=max", {400, 266}}
          ] do
        {:ok, parsed} = provider.parse(options)
        {:ok, pipeline} = Image.Plug.Pipeline.Normaliser.normalise(parsed)
        {:ok, resized} = Interpreter.execute(pipeline, image)
        assert {Image.width(resized), Image.height(resized)} == expected, options
      end
    end

    test "Cloudflare with no fit keeps a smaller image at its size (scale-down)" do
      {:ok, pipeline} = Image.Plug.Provider.Cloudflare.Options.parse("width=1000,height=1000")
      {:ok, image} = Interpreter.execute(pipeline, Image.new!(800, 600))

      assert {Image.width(image), Image.height(image)} == {800, 600}
    end

    test "ImageKit maintain_ratio x/y crop in resized pixels, as its docs' example" do
      # Resized to 300×300, then a 300×200 area cropped from (0, 100):
      # resized rows 100..299, source rows 200..599, green then blue.
      image = imagekit("w-300,h-200,x-0,y-100", banded())

      assert Image.shape(image) == {300, 200, 3}
      assert rgb(image, 200, 10) == [0, 255, 0]
      assert rgb(image, 200, 190) == [0, 0, 255]
    end

    test "ImageKit extract crops the original without resizing" do
      # xc-300,yc-400 centres a 200×200 box on (300, 400): x 200..399,
      # y 300..499, the green and blue bands either side of x = 300.
      image = imagekit("w-200,h-200,cm-extract,xc-300,yc-400", banded())

      assert Image.shape(image) == {200, 200, 3}
      assert rgb(image, 5, 5) == [0, 127, 0]
      assert rgb(image, 150, 150) == [0, 0, 255]

      # x-100,y-350 puts the box's top-left corner at (100, 350), so it
      # spans rows 350..449: green, then blue from row 400.
      image = imagekit("w-100,h-100,cm-extract,x-100,y-350", banded())

      assert rgb(image, 0, 0) == [0, 127, 0]
      assert rgb(image, 99, 99) == [0, 0, 127]
    end

    # Measured on live ImageKit with a 600x600 image, 2026-12-13.
    test "ImageKit extract places a centre as the corner half the box before it" do
      # A centre near the right edge is cut short there, as a corner is.
      for options <- ["xc-550,yc-550", "x-450,yc-550", "xc-550,y-450"] do
        image = imagekit("w-200,h-200,cm-extract," <> options, Image.new!(600, 600))
        assert {options, Image.shape(image)} == {options, {150, 150, 3}}
      end

      # A centre with a fraction rounds the corner half up: 300.5 - 100.5 is
      # 200, as is 300 - 100.5 rounded, on a box 201 wide.
      for centre <- ["300.5", "300", "300.4"] do
        image = imagekit("w-201,h-200,cm-extract,yc-300,xc-" <> centre, banded())

        assert {centre, rgb(image, 99, 5), rgb(image, 100, 5)} ==
                 {centre, [0, 127, 0], [0, 255, 0]}
      end

      # A centre near the left edge starts the box at the edge.
      image = imagekit("w-200,h-200,cm-extract,xc-50,y-10", banded())
      assert Image.shape(image) == {200, 200, 3}

      # x-100,yc-400 is x-100,y-300: rows 300..499, green then blue from 400.
      image = imagekit("w-200,h-200,cm-extract,x-100,yc-400", banded())
      assert rgb(image, 5, 5) == [0, 127, 0]
      assert rgb(image, 5, 150) == [0, 0, 127]
    end

    # Measured on live ImageKit with an 864x576 image, 2026-12-13.
    test "ImageKit extract takes a missing dimension from the aspect ratio" do
      image = imagekit("w-100,cm-extract,fo-left", banded())

      assert Image.shape(image) == {100, 100, 3}
      assert rgb(image, 50, 50) == [0, 127, 0]

      for {options, shape} <- [{"w-301", {301, 201, 3}}, {"h-199", {299, 199, 3}}] do
        image = imagekit(options <> ",cm-extract", Image.new!(864, 576))
        assert Image.shape(image) == shape
      end
    end

    # Measured on live ImageKit, 2026-12-13.
    test "ImageKit extract cuts a box short where it runs past an edge" do
      for {options, shape} <- [
            {"w-300,h-200,cm-extract,x-800", {64, 200, 3}},
            {"w-300,h-200,cm-extract,x-800,y-500", {64, 76, 3}},
            {"w-1000,h-200,cm-extract,x-10", {854, 200, 3}}
          ] do
        image = imagekit(options, Image.new!(864, 576))
        assert {options, Image.shape(image)} == {options, shape}
      end
    end

    test "ImageKit at_least covers the box without cropping" do
      {:ok, landscape} =
        Image.open(Path.expand("../../../fixtures/images/landscape.jpg", __DIR__))

      image = imagekit("w-100,h-100,c-at_least", landscape)

      assert {150, 100, _bands} = Image.shape(image)
    end

    test "crop with a compass gravity never enlarges" do
      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Operations.Resize{
          width: 100,
          height: 100,
          fit: :crop,
          gravity: :west
        })

      {:ok, resized} = Interpreter.execute(pipeline, red_green())

      assert {40, 10, _bands} = Image.shape(resized)
    end
  end

  test "Segment is a no-operation placeholder", %{image: image} do
    pipeline =
      Pipeline.new()
      |> Pipeline.append(%Operations.Segment{kind: :foreground})

    assert {:ok, ^image} = Interpreter.execute(pipeline, image)
  end

  describe "Draw" do
    defp watermark_resolver do
      fn _source ->
        Image.open(@watermark)
      end
    end

    test "composes a watermark at the configured offset", %{image: image} do
      layer = %Operations.Draw.Layer{
        source: Image.Plug.Source.hosted("acct", "wm.png"),
        position: {:offset, [top: nil, right: 10, bottom: 10, left: nil]}
      }

      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Operations.Draw{layers: [layer]})

      assert {:ok, composed} =
               Interpreter.execute(pipeline, image, resolve_layer_source: watermark_resolver())

      # Composing should not change the base dimensions.
      assert Image.width(composed) == Image.width(image)
      assert Image.height(composed) == Image.height(image)
    end

    test "composes multiple layers in declared order", %{image: image} do
      layer = %Operations.Draw.Layer{source: Image.Plug.Source.hosted("a", "b.png")}

      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Operations.Draw{layers: [layer, layer]})

      assert {:ok, composed} =
               Interpreter.execute(pipeline, image, resolve_layer_source: watermark_resolver())

      assert Image.width(composed) == Image.width(image)
    end

    test "errors when no resolver is supplied", %{image: image} do
      layer = %Operations.Draw.Layer{source: Image.Plug.Source.hosted("a", "b.png")}

      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Operations.Draw{layers: [layer]})

      assert {:error, %Error{tag: :invalid_option}} = Interpreter.execute(pipeline, image, [])
    end

    test "an empty Draw operation errors :not_implemented", %{image: image} do
      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Operations.Draw{layers: []})

      assert {:error, %Error{tag: :not_implemented}} =
               Interpreter.execute(pipeline, image, resolve_layer_source: watermark_resolver())
    end

    test "resizes the layer when width/height set", %{image: image} do
      layer = %Operations.Draw.Layer{
        source: Image.Plug.Source.hosted("a", "b.png"),
        width: 25,
        height: 25,
        fit: :cover
      }

      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Operations.Draw{layers: [layer]})

      assert {:ok, _composed} =
               Interpreter.execute(pipeline, image, resolve_layer_source: watermark_resolver())
    end
  end

  describe "Draw layer fields" do
    # A 100×80 opaque blue base and the layer drawn onto it.
    defp draw(overlay, fields, base \\ Image.new!(100, 80, color: [0, 0, 255])) do
      layer =
        struct!(Operations.Draw.Layer, [source: Image.Plug.Source.hosted("a", "b.png")] ++ fields)

      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Operations.Draw{layers: [layer]})

      Interpreter.execute(pipeline, base, resolve_layer_source: fn _source -> {:ok, overlay} end)
    end

    defp red(width, height) do
      Image.new!(width, height, color: [255, 0, 0])
    end

    defp at_origin do
      {:offset, [top: 0, right: nil, bottom: nil, left: 0]}
    end

    test "keeps an opaque base opaque" do
      {:ok, drawn} = draw(red(20, 10), position: at_origin())

      assert Image.shape(drawn) == {100, 80, 3}
      assert Image.get_pixel!(drawn, 5, 5) == @red
      assert Image.get_pixel!(drawn, 50, 50) == @blue
    end

    test "keeps a base's alpha band" do
      base = Image.new!(100, 80, color: [0, 0, 255, 255])
      {:ok, drawn} = draw(red(20, 10), [position: at_origin()], base)

      assert Image.shape(drawn) == {100, 80, 4}
    end

    test ":opacity blends the layer with the base" do
      {:ok, drawn} = draw(red(20, 10), position: at_origin(), opacity: 0.5)
      [r, g, b] = Image.get_pixel!(drawn, 5, 5)

      assert_in_delta r, 128, 2
      assert g == 0
      assert_in_delta b, 128, 2
      assert Image.get_pixel!(drawn, 50, 50) == @blue
    end

    test ":opacity of zero leaves the base unchanged" do
      {:ok, drawn} = draw(red(20, 10), position: at_origin(), opacity: 0.0)

      assert Image.get_pixel!(drawn, 5, 5) == @blue
    end

    test ":background fills a layer's transparent pixels" do
      transparent = Image.new!(20, 10, color: [255, 0, 0, 0])

      {:ok, without} = draw(transparent, position: at_origin())
      {:ok, with} = draw(transparent, position: at_origin(), background: "#00ff00")

      assert Image.get_pixel!(without, 5, 5) == @blue
      assert Image.get_pixel!(with, 5, 5) == @green
    end

    test "repeat: true tiles the layer over the whole base" do
      {:ok, drawn} = draw(red(20, 10), repeat: true)

      for {x, y} <- [{0, 0}, {99, 0}, {0, 79}, {99, 79}, {50, 40}] do
        assert Image.get_pixel!(drawn, x, y) == @red
      end
    end

    test "repeat: :x tiles a row at the layer's vertical position" do
      position = {:offset, [top: 30, right: nil, bottom: nil, left: 40]}
      {:ok, drawn} = draw(red(20, 10), repeat: :x, position: position)

      assert Image.get_pixel!(drawn, 0, 35) == @red
      assert Image.get_pixel!(drawn, 99, 35) == @red
      assert Image.get_pixel!(drawn, 50, 5) == @blue
      assert Image.get_pixel!(drawn, 50, 70) == @blue
    end

    test "repeat: :y tiles a column at the layer's horizontal position" do
      position = {:offset, [top: 30, right: nil, bottom: nil, left: 40]}
      {:ok, drawn} = draw(red(20, 10), repeat: :y, position: position)

      assert Image.get_pixel!(drawn, 45, 0) == @red
      assert Image.get_pixel!(drawn, 45, 79) == @red
      assert Image.get_pixel!(drawn, 5, 40) == @blue
      assert Image.get_pixel!(drawn, 90, 40) == @blue
    end

    test "fit: :pad pads the layer to its box transparently" do
      {:ok, drawn} = draw(red(20, 10), position: at_origin(), width: 40, height: 40, fit: :pad)

      # Contained to 40×20 and centred in the 40×40 box.
      assert Image.get_pixel!(drawn, 20, 5) == @blue
      assert Image.get_pixel!(drawn, 20, 20) == @red
      assert Image.get_pixel!(drawn, 20, 35) == @blue
    end

    test "fit: :pad with a background fills the padding" do
      {:ok, drawn} =
        draw(red(20, 10),
          position: at_origin(),
          width: 40,
          height: 40,
          fit: :pad,
          background: "#00ff00"
        )

      assert Image.get_pixel!(drawn, 20, 5) == @green
      assert Image.get_pixel!(drawn, 20, 20) == @red
    end

    test "fit: :pad_scale_down pads the layer without enlarging it" do
      {:ok, drawn} =
        draw(red(20, 10), position: at_origin(), width: 40, height: 40, fit: :pad_scale_down)

      # Kept at 20×10 and centred in the 40×40 box.
      assert Image.get_pixel!(drawn, 20, 14) == @blue
      assert Image.get_pixel!(drawn, 20, 20) == @red
      assert Image.get_pixel!(drawn, 5, 20) == @blue
    end

    test "fit: :scale_down never enlarges the layer" do
      {:ok, contained} = draw(red(20, 10), position: at_origin(), width: 40, fit: :contain)
      {:ok, scaled_down} = draw(red(20, 10), position: at_origin(), width: 40, fit: :scale_down)

      assert Image.get_pixel!(contained, 30, 5) == @red
      assert Image.get_pixel!(scaled_down, 30, 5) == @blue
    end

    test ":gravity chooses the part a cover crop keeps" do
      {:ok, overlay} = Image.compose(red(40, 10), Image.new!(20, 10, color: @green), x: 20, y: 0)
      fields = [position: at_origin(), width: 10, height: 10, fit: :cover]

      {:ok, east} = draw(overlay, [gravity: :east] ++ fields)
      {:ok, west} = draw(overlay, [gravity: :west] ++ fields)

      assert Image.get_pixel!(east, 5, 5) == @green
      assert Image.get_pixel!(west, 5, 5) == @red
    end
  end

  # Measured on ImageKit (2026-12-12): where a layer of 100×20 stands on an
  # image of 400×400, clamped to it.
  describe "Draw layer position {:inside, across, down}" do
    test "matches ImageKit's for each of its parameters" do
      for {options, at} <- [
            {"", {150, 190}},
            {"lx-35", {35, 0}},
            {"lx-N10,ly-N20", {290, 360}},
            {"lxc-100,lyc-N50", {50, 340}},
            {"lap-right,lx-N50", {250, 200}},
            {"lfo-bottom_right", {300, 380}},
            {"lfo-top", {150, 0}},
            {"lx-1000,ly-1000", {300, 380}},
            {"lxc-0", {0, 0}}
          ] do
        assert {options, layer_at(options, {100, 20})} == {options, at}
      end

      # The half pixel of an odd margin rounds up.
      assert layer_at("", {101, 31}) == {150, 185}
    end

    test "clips a layer larger than the image, from its top left" do
      assert layer_at("", {500, 20}) == {0, 190}
      assert layer_at("lx-N10", {500, 20}) == {0, 0}
    end

    defp layer_at(position, {width, height}) do
      {:ok, pipeline} =
        Image.Plug.Provider.ImageKit.Options.parse("l-image,i-a.png,t-false,#{position},l-end")

      base = Image.new!(400, 400, color: [0, 0, 255])
      overlay = Image.new!(width, height, color: [255, 0, 0])

      {:ok, drawn} =
        Interpreter.execute(pipeline, base,
          resolve_layer_source: fn _source -> {:ok, overlay} end
        )

      assert Image.shape(drawn) == {400, 400, 3}
      {:ok, {left, top, _width, _height}} = Image.find_trim(drawn, background: [0, 0, 255])
      {left, top}
    end
  end

  describe "Draw layer operations" do
    defp render_layers(options, images) do
      {:ok, pipeline} = Image.Plug.Provider.ImageKit.Options.parse(options)
      {:ok, pipeline} = Image.Plug.Pipeline.Normaliser.normalise(pipeline)
      resolve = fn source -> Map.fetch(images, source.ref) end

      Interpreter.execute(pipeline, Image.new!(400, 400, color: [0, 0, 255]),
        resolve_layer_source: resolve
      )
    end

    test "change the layer and not the image under it" do
      images = %{"/a.png" => Image.new!(200, 100, color: [255, 0, 0])}
      options = "l-image,i-a.png,t-false,w-100,b-5_00FF00,lx-0,ly-0,l-end"
      {:ok, drawn} = render_layers(options, images)

      assert Image.shape(drawn) == {400, 400, 3}
      assert Image.get_pixel!(drawn, 2, 2) == [0, 255, 0]
      assert Image.get_pixel!(drawn, 50, 30) == [255, 0, 0]
      assert Image.get_pixel!(drawn, 109, 59) == [0, 255, 0]
      assert Image.get_pixel!(drawn, 111, 30) == [0, 0, 255]
    end

    test "draw a nested layer on the layer, placed within it" do
      images = %{
        "/a.png" => Image.new!(200, 100, color: [255, 0, 0]),
        "/b.png" => Image.new!(20, 20, color: [0, 255, 0])
      }

      options =
        "l-image,i-a.png,t-false,lx-100,ly-100,l-image,i-b.png,t-false,lx-N5,ly-5,l-end,l-end"

      {:ok, drawn} = render_layers(options, images)

      assert Image.get_pixel!(drawn, 110, 110) == [255, 0, 0]
      assert Image.get_pixel!(drawn, 285, 115) == [0, 255, 0]
      assert Image.get_pixel!(drawn, 297, 115) == [255, 0, 0]
    end

    test "are held to :max_pixels" do
      images = %{"/a.png" => Image.new!(200, 100, color: [255, 0, 0])}
      {:ok, pipeline} = Image.Plug.Provider.ImageKit.Options.parse("l-image,i-a.png,w-5000,l-end")

      assert {:error, %Image.Plug.Error{tag: :output_too_large}} =
               Interpreter.execute(pipeline, Image.new!(400, 400),
                 resolve_layer_source: fn source -> Map.fetch(images, source.ref) end,
                 max_pixels: 1_000_000
               )
    end
  end

  describe "Resize gravity: :face — no :image_vision" do
    @describetag :face_aware

    test "falls back to :attention saliency crop when Image.FaceDetection is absent",
         %{image: image} do
      # The wire-up is gated at runtime via
      # `Code.ensure_loaded?(Image.FaceDetection)`. When the
      # optional dep is missing, `gravity: :face` should
      # complete the resize via the saliency fallback rather
      # than erroring.
      if Code.ensure_loaded?(Image.FaceDetection) do
        :skipped
      else
        pipeline =
          Pipeline.new()
          |> Pipeline.append(%Operations.Resize{
            width: 200,
            height: 200,
            fit: :cover,
            gravity: :face
          })

        assert {:ok, resized} = Interpreter.execute(pipeline, image)
        assert Image.width(resized) <= 200
        assert Image.height(resized) <= 200
      end
    end
  end

  # These run only where face detection works: `image_vision` with
  # ortex, which this project's CI does not install.
  describe "face detection, with :image_vision" do
    if not Code.ensure_loaded?(Image.FaceDetection) do
      @describetag skip: "needs Image.FaceDetection (image_vision with ortex)"
    end

    # A loud checkerboard at the left of a 3:1 grey canvas and the
    # portrait at its right: saliency crops to the checkerboard, face
    # gravity to the face. A canvas this wide needs image_vision 0.6,
    # which detects without stretching the image out of shape.
    defp face_and_decoy do
      {:ok, portrait} = Image.open(@portrait)

      Image.new!(1200, 400, color: [128, 128, 128])
      |> Image.compose!(checkerboard(200, 25), x: 40, y: 100)
      |> Image.compose!(portrait, x: 880, y: 36)
    end

    defp checkerboard(size, cell) do
      {:ok, coordinates} = Vix.Vips.Operation.xyz(size, size)
      [x, y] = Enum.map([0, 1], &Vix.Vips.Operation.extract_band!(coordinates, &1))

      parity =
        x
        |> cells(cell)
        |> Vix.Vips.Operation.boolean!(cells(y, cell), :VIPS_OPERATION_BOOLEAN_EOR)
        |> Vix.Vips.Operation.boolean_const!(:VIPS_OPERATION_BOOLEAN_AND, [1])
        |> Vix.Vips.Operation.relational_const!(:VIPS_OPERATION_RELATIONAL_EQUAL, [1.0])

      Vix.Vips.Operation.ifthenelse!(
        parity,
        Image.new!(size, size, color: [255, 220, 0]),
        Image.new!(size, size, color: [220, 0, 40])
      )
    end

    defp cells(coordinate, cell) do
      coordinate
      |> Vix.Vips.Operation.linear!([1 / cell], [0.0])
      |> Vix.Vips.Operation.cast!(:VIPS_FORMAT_INT)
    end

    defp render_with(provider, options, image) do
      {:ok, parsed} = provider.parse(options)
      {:ok, pipeline} = Image.Plug.Pipeline.Normaliser.normalise(parsed)
      {:ok, rendered} = Interpreter.execute(pipeline, image)
      rendered
    end

    defp face?(image) do
      match?({:ok, _crop}, Image.Plug.FaceAware.face_crop(image, 0.5))
    end

    test "each provider's face gravity crops to the face, where saliency does not" do
      image = face_and_decoy()
      assert face?(image)

      for {provider, face, saliency} <- [
            {Image.Plug.Provider.Cloudflare.Options,
             "width=250,height=340,fit=cover,gravity=face",
             "width=250,height=340,fit=cover,gravity=auto"},
            {Image.Plug.Provider.Cloudinary.Options, "w_250,h_340,c_fill,g_face",
             "w_250,h_340,c_fill,g_auto"},
            {Image.Plug.Provider.ImageKit.Options, "w-250,h-340,fo-face", "w-250,h-340,fo-auto"},
            {Image.Plug.Provider.Imgix.Options, "w=250&h=340&fit=crop&crop=faces",
             "w=250&h=340&fit=crop&crop=entropy"}
          ] do
        assert {face, face?(render_with(provider, face, image))} == {face, true}
        assert {saliency, face?(render_with(provider, saliency, image))} == {saliency, false}
      end
    end

    test "a source stored turned is made upright before the face is found" do
      {:ok, portrait} = Image.open(@portrait)
      cloudinary = Image.Plug.Provider.Cloudinary.Options
      upright = render_with(cloudinary, "w_200,h_200,c_fill,g_face", portrait)
      assert face?(upright)

      # The portrait stored turned by each angle, with the EXIF
      # orientation that turns it back for viewing, crops exactly as
      # the upright portrait does.
      for {angle, orientation} <- [{90.0, 8}, {180.0, 3}, {270.0, 6}] do
        {:ok, stored} = Image.rotate(portrait, angle)
        {:ok, tagged} = Image.set_orientation(stored, orientation)
        cropped = render_with(cloudinary, "w_200,h_200,c_fill,g_face", tagged)

        difference =
          cropped
          |> Vix.Vips.Operation.subtract!(upright)
          |> Vix.Vips.Operation.abs!()
          |> Vix.Vips.Operation.max!()
          |> elem(0)

        assert {orientation, difference} == {orientation, 0.0}
      end
    end

    test "a padded image is not cropped to its face" do
      image = face_and_decoy()

      for gravity <- [:center, :face] do
        resize = %Operations.Resize{width: 300, height: 300, fit: :pad, gravity: gravity}
        assert {:ok, padded} = Interpreter.execute(%Pipeline{operations: [resize]}, image)
        assert {:ok, {0, 100, 300, 100}} = Image.find_trim(padded, background: :white)
      end
    end

    test "Cloudinary e_pixelate_faces pixelates the face and leaves the rest" do
      image = face_and_decoy()

      pixelated =
        render_with(Image.Plug.Provider.Cloudinary.Options, "e_pixelate_faces:20", image)

      assert Image.get_pixel!(pixelated, 100, 150) == Image.get_pixel!(image, 100, 150)
      assert face?(image)
      refute face?(pixelated)

      automatic =
        render_with(Image.Plug.Provider.Cloudinary.Options, "e_pixelate_faces", image)

      refute face?(automatic)
    end
  end

  describe "Sharpen" do
    defp sharpened(operation, image) do
      Pipeline.new()
      |> Pipeline.append(operation)
      |> Interpreter.execute(image)
    end

    # Dark grey on the left, light grey on the right.
    defp grey_step do
      Image.new!(40, 20, color: [90, 90, 90])
      |> Image.Draw.rect!(20, 0, 20, 20, color: [150, 150, 150])
    end

    test "the default method is Image.sharpen/2" do
      {:ok, sharpened} = sharpened(%Operations.Sharpen{sigma: 2.0}, grey_step())
      assert Image.to_list(sharpened) == Image.to_list(Image.sharpen!(grey_step(), sigma: 2.0))
    end

    test "method: :unsharp_mask is Image.unsharp_mask/2 with the operation's fields" do
      for {operation, options} <- [
            {%Operations.Sharpen{average: :box, amount: 2.0}, [average: :box, amount: 2.0]},
            {%Operations.Sharpen{sigma: 1.5, radius: 2, threshold: 0.02},
             [sigma: 1.5, radius: 2, threshold: 0.02]}
          ] do
        {:ok, sharpened} = sharpened(%{operation | method: :unsharp_mask}, grey_step())
        expected = Image.unsharp_mask!(grey_step(), options)
        assert Image.to_list(sharpened) == Image.to_list(expected)
        refute Image.to_list(sharpened) == Image.to_list(grey_step())
      end
    end

    test "light: :linear sharpens light and gives back the image's color space" do
      operation = %Operations.Sharpen{method: :unsharp_mask, sigma: 1.7}
      {:ok, encoded} = sharpened(operation, grey_step())
      {:ok, linear} = sharpened(%{operation | light: :linear}, grey_step())

      assert Image.colorspace(linear) == :srgb
      assert Image.get_pixel!(linear, 19, 10) < Image.get_pixel!(encoded, 19, 10)
    end

    test "alpha: :keep leaves the opacity as it is, :sharpen does not" do
      image =
        Image.new!(40, 20, color: [90, 90, 90, 100], bands: 4)
        |> Image.Draw.rect!(20, 0, 20, 20, color: [150, 150, 150, 200])

      operation = %Operations.Sharpen{method: :unsharp_mask, sigma: 1.0}
      {:ok, kept} = sharpened(%{operation | alpha: :keep}, image)
      {:ok, sharpened} = sharpened(operation, image)

      assert List.last(Image.get_pixel!(kept, 19, 10)) == 100
      assert List.last(Image.get_pixel!(sharpened, 19, 10)) < 100
    end

    test "an amount of 0.0 or a sigma of 0.0 changes nothing" do
      for operation <- [
            %Operations.Sharpen{},
            %Operations.Sharpen{method: :unsharp_mask, amount: 0.0}
          ] do
        {:ok, image} = sharpened(operation, grey_step())
        assert Image.to_list(image) == Image.to_list(grey_step())
      end
    end
  end

  describe "Blur" do
    defp blurred(operation, image) do
      Pipeline.new()
      |> Pipeline.append(operation)
      |> Interpreter.execute(image)
    end

    # Black on the left, white on the right.
    defp step do
      Image.new!(40, 20, color: :black)
      |> Image.Draw.rect!(20, 0, 20, 20, color: :white)
    end

    defp grey_at(image, x, y) do
      image
      |> Image.get_pixel!(x, y)
      |> hd()
    end

    test "light: :linear averages light, :encoded averages pixel values" do
      blur = %Operations.Blur{sigma: 3.0, mask: :full}
      {:ok, encoded} = blurred(blur, step())
      {:ok, linear} = blurred(%{blur | light: :linear}, step())

      # One half of white, as a value and as light.
      assert_in_delta (grey_at(encoded, 19, 10) + grey_at(encoded, 20, 10)) / 2, 127.5, 1
      assert grey_at(linear, 19, 10) < 188 and grey_at(linear, 20, 10) > 188
      assert Image.colorspace(linear) == :srgb
    end

    test "mask: :full reaches further than :short" do
      {:ok, short} = blurred(%Operations.Blur{sigma: 3.0}, step())
      {:ok, full} = blurred(%Operations.Blur{sigma: 3.0, mask: :full}, step())

      assert grey_at(short, 13, 10) == 0
      assert grey_at(full, 13, 10) > 0
    end

    test "edges: :mirror reflects the image, :copy repeats its edge pixels" do
      # A white column one pixel in from the left edge.
      image =
        Image.new!(40, 20, color: :black)
        |> Image.Draw.rect!(1, 0, 1, 20, color: :white)

      blur = %Operations.Blur{sigma: 2.0, mask: :full}
      {:ok, copied} = blurred(blur, image)
      {:ok, mirrored} = blurred(%{blur | edges: :mirror}, image)

      weight = fn distance ->
        :math.exp(-distance * distance / 8) / (2 * :math.sqrt(2 * :math.pi()))
      end

      assert_in_delta grey_at(copied, 0, 10), 255 * weight.(1), 2
      assert_in_delta grey_at(mirrored, 0, 10), 255 * (weight.(1) + weight.(2)), 2
    end

    test "keeps the size, bands and format, of any image and at any strength" do
      rgba = Image.new!(30, 20, color: [10, 200, 30, 128], bands: 4)
      grey = Image.to_colorspace!(step(), :bw)
      pixel = Image.new!(1, 1, color: [10, 20, 30])

      for image <- [step(), rgba, grey, pixel],
          sigma <- [0.7, 5.0, 176.0],
          edges <- [:copy, :mirror],
          light <- [:encoded, :linear] do
        blur = %Operations.Blur{sigma: sigma, mask: :full, edges: edges, light: light}
        assert {:ok, blurred} = blurred(blur, image)
        assert Image.shape(blurred) == Image.shape(image)
        assert Image.band_format(blurred) == Image.band_format(image)
        assert Image.colorspace(blurred) == Image.colorspace(image)
      end

      blur = %Operations.Blur{sigma: 5.0, mask: :full, edges: :mirror, light: :linear}
      {:ok, flat} = blurred(blur, rgba)
      assert Image.get_pixel!(flat, 0, 0) == [10, 200, 30, 128]
    end
  end

  describe "Colorspace to a profile" do
    for {target, description} <- [
          adobe_rgb: "Compatible with Adobe RGB (1998)",
          apple_rgb: "Compatible with Apple Generic RGB"
        ] do
      test "#{target} converts and embeds its profile" do
        pipeline =
          Pipeline.append(Pipeline.new(), %Operations.Colorspace{target: unquote(target)})

        {:ok, result} = Interpreter.execute(pipeline, Image.new!(2, 2, color: [255, 0, 0]))
        {:ok, profile} = Vix.Vips.Image.header_value(result, "icc-profile-data")

        assert String.contains?(profile, unquote(description))
        refute Image.get_pixel!(result, 0, 0) == [255, 0, 0]
      end
    end
  end

  describe "Cartoonify" do
    test "renders Image.cartoonify/2 with the line strength and colour reduction" do
      image = Image.open!("test/fixtures/images/landscape.jpg")

      for {line_strength, color_reduction} <- [{50, 40}, {0, 100}, {100, :bw}] do
        cartoon = %Operations.Cartoonify{
          line_strength: line_strength,
          color_reduction: color_reduction
        }

        {:ok, result} = Interpreter.execute(Pipeline.append(Pipeline.new(), cartoon), image)

        {:ok, expected} =
          Image.cartoonify(image, line_strength: line_strength, color_reduction: color_reduction)

        assert Image.shape(result) == Image.shape(expected)
        assert {:ok, +0.0, _} = Image.compare(result, expected)
      end
    end
  end

  describe "Posterize" do
    defp posterized(image, levels) do
      pipeline = Pipeline.append(Pipeline.new(), %Operations.Posterize{levels: levels})
      {:ok, normalised} = Image.Plug.Pipeline.Normaliser.normalise(pipeline)
      {:ok, result} = Interpreter.execute(normalised, image)
      result
    end

    test "256 levels leave an 8-bit image as it is" do
      image = Image.open!("test/fixtures/images/landscape.jpg")
      assert {:ok, +0.0, _} = Image.compare(posterized(image, 256), image)
    end

    test "256 levels quantise a 16-bit image as Image.posterize/2 does" do
      {:ok, image} =
        Vix.Vips.Operation.linear(Image.new!(4, 4, color: [10, 20, 30]), [257.0], [100.0])

      {:ok, image} = Image.cast(image, {:u, 16})
      {:ok, expected} = Image.posterize(image, 256)

      result = posterized(image, 256)

      assert Vix.Vips.Image.format(result) == :VIPS_FORMAT_USHORT
      assert Image.get_pixel!(result, 0, 0) == Image.get_pixel!(expected, 0, 0)
      refute Image.get_pixel!(result, 0, 0) == Image.get_pixel!(image, 0, 0)
    end
  end

  describe "Pixelate" do
    test "keeps the size of the image at every block size" do
      {:ok, image} = Image.open(@landscape, access: :random)

      for scale <- [0.5, 0.3, 0.05, 0.017, 0.001, 1.0e-9, {:auto, 1}, {:auto, 3}] do
        assert {:ok, pixelated} =
                 Pipeline.new()
                 |> Pipeline.append(%Operations.Pixelate{scale: scale})
                 |> Interpreter.execute(image)

        assert {scale, Image.shape(pixelated)} == {scale, Image.shape(image)}
      end
    end

    test "sizes the blocks from the image" do
      {:ok, image} = Image.open(@landscape, access: :random)

      # 1000x666 gives 12 blocks across, of 83.3 pixels.
      {:ok, pixelated} =
        Pipeline.new()
        |> Pipeline.append(%Operations.Pixelate{scale: {:auto, 1}})
        |> Interpreter.execute(image)

      row = for x <- 0..999, do: Image.get_pixel!(pixelated, x, 300)
      blocks = Enum.dedup(row)
      assert length(blocks) in 11..12
    end
  end

  describe "PixelateFaces" do
    test "no-operations when :image_vision isn't loaded", %{image: image} do
      if Code.ensure_loaded?(Image.FaceDetection) do
        :skipped
      else
        pipeline =
          Pipeline.new()
          |> Pipeline.append(%Operations.PixelateFaces{scale: 0.05})

        # Without face detection, the operation silently returns the
        # input unchanged — so the request still succeeds.
        assert {:ok, _result} = Interpreter.execute(pipeline, image)
      end
    end
  end

  describe "IccTransform" do
    test "applies a built-in profile via Image.to_colorspace/3", %{image: image} do
      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Operations.IccTransform{profile: :srgb, intent: :perceptual})

      assert {:ok, converted} = Interpreter.execute(pipeline, image)
      assert Image.width(converted) == Image.width(image)
    end

    test "rejects an unknown profile with a structured error", %{image: image} do
      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Operations.IccTransform{profile: :not_a_real_profile})

      assert {:error, %Error{tag: :pipeline_failed}} = Interpreter.execute(pipeline, image)
    end
  end

  describe "Opacity" do
    test "scales the alpha band, adding one when the image has none" do
      image = Image.new!(4, 4, color: [10, 20, 30])

      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Operations.Opacity{factor: 0.5})

      assert {:ok, translucent} = Interpreter.execute(pipeline, image)
      assert Image.has_alpha?(translucent)
      assert Image.get_pixel!(translucent, 1, 1) == [10, 20, 30, 127]
    end
  end

  describe "Rotate corners" do
    test "opaque_corners colours those of an image without transparency only" do
      operation = %Operations.Rotate{angle: 45, opaque_corners: "red"}

      for {color, corner} <- [{[0, 0, 255], [255, 0, 0, 255]}, {[0, 0, 255, 255], [0, 0, 0, 0]}] do
        image = Image.new!(40, 40, color: color)
        assert {:ok, rotated} = Interpreter.execute(%Pipeline{operations: [operation]}, image)
        assert Image.get_pixel!(rotated, 0, 0) == corner
      end
    end

    test "jpeg_corners colours them only when the output is JPEG" do
      image = Image.new!(40, 40, color: [0, 0, 255])
      operation = %Operations.Rotate{angle: 45, jpeg_corners: "white"}
      pipeline = Pipeline.append(Pipeline.new(), operation)

      assert {:ok, jpeg} = Interpreter.execute(pipeline, image, output_format: :jpeg)
      assert Image.get_pixel!(jpeg, 0, 0) == [255, 255, 255, 255]

      for options <- [[], [output_format: :png]] do
        assert {:ok, rotated} = Interpreter.execute(pipeline, image, options)

        assert List.last(Image.get_pixel!(rotated, 0, 0)) == 0
      end
    end
  end

  describe "Resize with dpr" do
    test "works out a missing side from the scaled one" do
      # 100 wide is 66.67 high, so 200 wide is 133, not twice 67.
      for fit <- [:squeeze, :contain, :cover] do
        operation = %Operations.Resize{width: 100, dpr: 2, fit: fit}
        pipeline = Pipeline.append(Pipeline.new(), operation)

        assert {:ok, resized} = Interpreter.execute(pipeline, Image.new!(864, 576))
        assert {fit, Image.shape(resized)} == {fit, {200, 133, 3}}
      end
    end

    test "rounds a decimal scale to whole pixels" do
      # Live imgix, ImageKit and Cloudinary all give these sizes.
      for {width, dpr, size} <- [
            {100, 1.5, {150, 100}},
            {101, 1.5, {152, 101}},
            {105, 1.1, {116, 77}},
            {100, 0.5, {50, 33}}
          ] do
        assert {width, dpr,
                resized_size(%Operations.Resize{width: width, dpr: dpr, fit: :squeeze})} ==
                 {width, dpr, size}
      end
    end

    test "scales an extracted region by a decimal" do
      resize = %Operations.Resize{width: 101, height: 99, dpr: 1.5, fit: :extract}
      assert resized_size(resize) == {152, 149}
    end
  end

  describe "Resize with relative sides" do
    defp resized_size(%Operations.Resize{} = resize, image \\ Image.new!(864, 576)) do
      pipeline = Pipeline.append(Pipeline.new(), resize)
      assert {:ok, resized} = Interpreter.execute(pipeline, image)
      {Image.width(resized), Image.height(resized)}
    end

    # The sizes live Cloudinary gives its 864x576 sample image.
    test ":down rounds down before the density is applied" do
      for {fraction, dpr, size} <- [
            {0.5, 1, {432, 288}},
            {0.33, 1, {285, 190}},
            {0.33, 1.5, {428, 285}},
            {0.29, 1, {250, 167}},
            {1.5, 1, {1296, 864}},
            {0.0001, 1, {1, 1}}
          ] do
        side = {:relative, fraction, :down}
        resize = %Operations.Resize{width: side, height: side, dpr: dpr, fit: :squeeze}
        assert {fraction, dpr, resized_size(resize)} == {fraction, dpr, size}
      end
    end

    # The sizes live Cloudinary gives its 864x576 sample image for c_fit
    # with a dpr_ written as a decimal.
    test "box_rounding: :toward_source rounds each side of the box toward the image's" do
      for {width, height, dpr, size} <- [
            {0.41, 0.41, 1.0, {355, 237}},
            {0.41, 0.41, 1.37, {486, 324}},
            {0.33, 0.33, 1.5, {428, 285}},
            {0.41, nil, 2.0, {709, 473}},
            {0.5, 0.2, 2.0, {347, 231}},
            {0.41, 0.41, 3.0, {1062, 708}},
            {0.7, nil, 1.5, {906, 604}}
          ] do
        resize = %Operations.Resize{
          width: nearest(width),
          height: nearest(height),
          dpr: dpr,
          whole_pixels?: true,
          box_rounding: :toward_source
        }

        assert {width, height, dpr, resized_size(resize)} == {width, height, dpr, size}
      end

      in_pixels = %Operations.Resize{
        width: 355,
        dpr: 1.37,
        whole_pixels?: true,
        box_rounding: :toward_source
      }

      assert resized_size(in_pixels) == {487, 325}
    end

    test "box_rounding: :nearest rounds each side of the box to the nearest" do
      resize = %Operations.Resize{
        width: nearest(0.41),
        height: nearest(0.41),
        dpr: 1.37,
        whole_pixels?: true
      }

      assert resized_size(resize) == {485, 323}
    end

    # The sizes live imgix gives a 4136x2757 image.
    test ":nearest rounds once, after the density is applied" do
      image = Image.new!(4136, 2757)

      for {width, height, dpr, size} <- [
            {0.1, nil, 1.5, {620, 413}},
            {nil, 0.1, 1.5, {621, 414}},
            {1, nil, 1, {4136, 2757}}
          ] do
        resize = %Operations.Resize{width: nearest(width), height: nearest(height), dpr: dpr}
        assert {width, height, dpr, resized_size(resize, image)} == {width, height, dpr, size}
      end
    end

    defp nearest(nil) do
      nil
    end

    defp nearest(fraction) do
      {:relative, fraction, :nearest}
    end

    test "a ratio takes the missing side from a relative one" do
      image = Image.new!(260, 53)
      half = {:relative, 0.5, :nearest}
      wide = %Operations.Resize{width: half, height: {:ratio, 2 / 3}, fit: :cover}
      high = %Operations.Resize{width: {:ratio, 3 / 2}, height: half, fit: :cover}

      assert resized_size(wide, image) == {130, 87}
      assert resized_size(high, image) == {40, 27}
    end

    test "a relative region is cut at its relative offset" do
      half = {:relative, 0.5, :down}

      image =
        Image.new!(864, 576)
        |> Image.Draw.rect!(86, 58, 432, 288, color: :red)

      resize = %Operations.Resize{
        width: half,
        height: half,
        fit: :extract,
        gravity: {:crop_offset, {:relative, 0.1}, {:relative, 0.1}}
      }

      assert {:ok, region} =
               Pipeline.new()
               |> Pipeline.append(resize)
               |> Interpreter.execute(image)

      assert {432, 288, 3} = Image.shape(region)
      assert [255, 0, 0] = Image.get_pixel!(region, 0, 0)
      assert [255, 0, 0] = Image.get_pixel!(region, 431, 287)
    end

    test "a side is relative to the image as it enters the stage" do
      half = %Operations.Resize{width: {:relative, 0.5, :nearest}}

      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Operations.Resize{width: 200})
        |> Pipeline.append(%Operations.Stage{})
        |> Pipeline.append(half)

      assert {:ok, resized} = Interpreter.execute(pipeline, Image.new!(800, 400))
      assert {100, 50, 3} = Image.shape(resized)
    end
  end

  describe "Resize with whole_pixels?" do
    defp whole_pixels(resize, image) do
      pipeline = Pipeline.append(Pipeline.new(), %{resize | whole_pixels?: true})
      {:ok, resized} = Interpreter.execute(pipeline, image)
      resized
    end

    defp execute_resize(resize, image) do
      Interpreter.execute(Pipeline.append(Pipeline.new(), resize), image)
    end

    defp stretched(image, width, height) do
      Image.thumbnail!(image, "#{width}x#{height}", fit: :fill)
    end

    defp cut(image, left, top, width, height) do
      Image.crop!(image, left, top, width, height)
    end

    # `Image.compare/3` pads the smaller of two images, so the sizes are
    # compared first.
    defp difference(image, other) do
      assert Image.shape(image) == Image.shape(other)
      {:ok, difference, _image} = Image.compare(image, other)
      difference
    end

    setup do
      # 1000x666.
      {:ok, landscape: Image.open!(@landscape)}
    end

    test "a fit within the box stretches the image to the rounded box", %{landscape: image} do
      # 205 wide is 136.53 high, rounded to 137.
      for fit <- [:contain, :scale_down, :pad] do
        resized = whole_pixels(%Operations.Resize{width: 205, fit: fit}, image)
        assert {fit, difference(resized, stretched(image, 205, 137))} == {fit, 0.0}
      end
    end

    test "a reducing cover cuts whole pixels, the offset rounded down, then scales them",
         %{landscape: image} do
      # 100x200 cuts 333 of 333.33 wide, at 333 of 333.5.
      resized = whole_pixels(%Operations.Resize{width: 100, height: 200, fit: :cover}, image)
      expected = stretched(cut(image, 333, 0, 333, 666), 100, 200)
      assert difference(resized, expected) == 0.0

      one_to_the_right = stretched(cut(image, 334, 0, 333, 666), 100, 200)
      assert difference(resized, one_to_the_right) > 0.0
    end

    test "a point centres the cut, rounding half a pixel up", %{landscape: image} do
      # 400 less half of 333 is 233.5.
      resize = %Operations.Resize{
        width: 100,
        height: 200,
        fit: :crop,
        gravity: {:pixel, 400, 300}
      }

      expected = stretched(cut(image, 234, 0, 333, 666), 100, 200)
      assert difference(whole_pixels(resize, image), expected) == 0.0
    end

    test "the pixel the rounded side leaves over is cut at the gravity's side",
         %{landscape: image} do
      # 91x209 cuts 289 wide at 355, which scales to 91x210.
      for {gravity, top} <- [center: 0, north: 0, south: 1] do
        resize = %Operations.Resize{width: 91, height: 209, fit: :cover, gravity: gravity}
        scaled = stretched(cut(image, 355, 0, 289, 666), 91, 210)
        expected = cut(scaled, 0, top, 91, 209)

        assert {gravity, difference(whole_pixels(resize, image), expected)} ==
                 {gravity, 0.0}
      end
    end

    test "a cover given one side covers the box that side and the rounded other make",
         %{landscape: image} do
      # 205 wide makes a box of 205x137, which cuts 996 of 996.57 wide at 2.
      resized = whole_pixels(%Operations.Resize{width: 205, fit: :cover}, image)
      expected = stretched(cut(image, 2, 0, 996, 666), 205, 137)
      assert difference(resized, expected) == 0.0
    end

    test "an enlarging cover scales the image first, as without it", %{landscape: image} do
      resize = %Operations.Resize{width: 1201, height: 601, fit: :cover}
      pipeline = Pipeline.append(Pipeline.new(), resize)
      {:ok, expected} = Interpreter.execute(pipeline, image)
      assert difference(whole_pixels(resize, image), expected) == 0.0
    end
  end

  describe "Resize :cover placement" do
    setup do
      # 1000x666.
      {:ok, landscape: Image.open!(@landscape)}
    end

    test "a cover's spare half pixel goes after the box with :center_down", %{landscape: image} do
      # 101x200 covers at 300x200, with 199 columns to spare.
      resize = %Operations.Resize{width: 101, height: 200, fit: :cover}
      {:ok, down} = execute_resize(%{resize | x_position: {:center_down, 0}}, image)
      {:ok, at_99} = execute_resize(%{resize | x_position: {:start, 99}}, image)
      {:ok, default} = execute_resize(resize, image)
      {:ok, at_100} = execute_resize(%{resize | x_position: {:start, 100}}, image)

      assert difference(down, at_99) == 0.0
      assert difference(default, at_100) == 0.0
      assert difference(down, default) > 0.0
    end
  end

  describe "Equalize" do
    defp equalized(image) do
      pipeline = Pipeline.append(Pipeline.new(), %Operations.Equalize{})
      {:ok, equalized} = Interpreter.execute(pipeline, image)
      equalized
    end

    # Grey from 64 on the left to 191 on the right.
    defp dull_ramp do
      {:ok, ramp} = Vix.Vips.Operation.grey(256, 16)
      {:ok, ramp} = Vix.Vips.Operation.linear(ramp, [127.0], [64.0])
      {:ok, ramp} = Vix.Vips.Operation.cast(ramp, :VIPS_FORMAT_UCHAR)
      {:ok, ramp} = Vix.Vips.Operation.bandjoin([ramp, ramp, ramp])
      {:ok, ramp} = Vix.Vips.Operation.copy(ramp, interpretation: :VIPS_INTERPRETATION_sRGB)
      ramp
    end

    test "takes a narrow range of lightness to black and white" do
      equalized = equalized(dull_ramp())

      assert Image.shape(equalized) == {256, 16, 3}

      # The ends of the range are whole steps of lightness, out of about 50
      # here, so each can be a step, 5 levels, short.
      [dark, _, _] = Image.get_pixel!(equalized, 0, 8)
      [light, _, _] = Image.get_pixel!(equalized, 255, 8)
      assert_in_delta dark, 0, 5
      assert_in_delta light, 255, 5

      [middle, _, _] = Image.get_pixel!(equalized, 128, 8)
      assert_in_delta middle, 128, 12
    end

    test "leaves an image of one colour as it is" do
      for color <- [[0, 0, 0], [90, 120, 60], [255, 255, 255]] do
        equalized = equalized(Image.new!(8, 8, color: color))
        assert Image.get_pixel!(equalized, 4, 4) == color
      end
    end

    test "leaves a full range, and an alpha band, as they are" do
      full = equalized(dull_ramp())

      for x <- [0, 60, 128, 200, 255] do
        [before, _, _] = Image.get_pixel!(full, x, 8)
        [later, _, _] = Image.get_pixel!(equalized(full), x, 8)
        assert_in_delta later, before, 3
      end

      half_clear = Image.add_alpha!(dull_ramp(), 128)
      assert [dark, _, _, 128] = Image.get_pixel!(equalized(half_clear), 0, 8)
      assert_in_delta dark, 0, 5
    end

    # The image is read twice: for the range, and to stretch it.
    test "reads an image from a file" do
      equalized =
        @landscape
        |> Image.open!()
        |> equalized()

      assert {:ok, binary} = Image.write(equalized, :memory, suffix: ".jpg")
      assert Image.shape(Image.from_binary!(binary)) == Image.shape(Image.open!(@landscape))
    end
  end

  describe "Vignette" do
    defp vignette_alpha(strength, points, image \\ Image.new!(200, 200, color: [0, 0, 255])) do
      pipeline = Pipeline.append(Pipeline.new(), %Operations.Vignette{strength: strength})
      assert {:ok, vignetted} = Interpreter.execute(pipeline, image)

      for {x, y} <- points,
          do:
            Image.get_pixel!(vignetted, x, y)
            |> List.last()
    end

    # The alpha of the live CDN's 200x200 renderings, from the left edge to the
    # centre.
    test "fades the image to transparency as the live CDN does" do
      points = for x <- [0, 10, 20, 30, 40, 60, 99], do: {x, 100}

      for {strength, live} <- [
            {0.2, [6, 41, 127, 214, 249, 255, 255]},
            {0.5, [46, 77, 114, 153, 189, 235, 254]},
            {1.0, [63, 78, 95, 112, 129, 158, 186]}
          ],
          {alpha, expected} <- Enum.zip(vignette_alpha(strength, points), live) do
        assert_in_delta alpha, expected, 2
      end
    end

    test "a strength of 0.0 cuts a sharp ellipse" do
      assert vignette_alpha(0.0, [{15, 100}, {25, 100}, {100, 100}, {40, 40}]) == [0, 255, 255, 0]
    end

    test "keeps what was already transparent" do
      image = Image.new!(50, 50, color: [0, 0, 255, 0], bands: 4)
      assert vignette_alpha(0.2, [{25, 25}], image) == [0]
    end
  end

  describe "Rounded" do
    defp rounded(radius, image) do
      pipeline = Pipeline.append(Pipeline.new(), %Operations.Rounded{radius: radius})
      assert {:ok, rounded} = Interpreter.execute(pipeline, image)
      rounded
    end

    test ":max cuts out the ellipse that fills the image" do
      for {width, height} <- [{300, 150}, {150, 300}, {100, 100}, {101, 67}] do
        cut = rounded(:max, Image.new!(width, height, color: [0, 0, 255]))
        assert Image.shape(cut) == {width, height, 4}

        # The ellipse fills pi / 4 of its box.
        covered =
          cut[3]
          |> Image.average!()
          |> List.wrap()
          |> List.last()

        assert_in_delta covered / 255, :math.pi() / 4, 0.01

        # A quarter of the way along, where a pill would already be straight.
        assert List.last(Image.get_pixel!(cut, div(width, 4), 1)) == 0
      end
    end

    # Measured on ImageKit (2026-12-13): `w-100,h-60` with each radius.
    test ":circle cuts the square out once the radius is past half the longer side" do
      for {radius, shape} <- [
            {20, {100, 60, 4}},
            {31, {100, 60, 4}},
            {50, {100, 60, 4}},
            {51, {60, 60, 4}}
          ] do
        assert {radius, circle(radius)} == {radius, shape}
      end

      assert circle(:max) == {60, 60, 4}
    end

    # ImageKit keeps the square at the centre rounded down, and cuts a
    # bordered image back to the size the URL asked for from the top left
    # (measured on the live CDN, 2026-12-13).
    test ":circle centres the square rounding down" do
      image = Image.new!(100, 61, color: [0, 0, 255])
      {:ok, image} = Image.Draw.rect(image, 0, 0, 21, 61, color: [255, 0, 0])
      operation = %Operations.Rounded{radius: :max, circle: true}
      {:ok, cut} = Interpreter.execute(Pipeline.append(Pipeline.new(), operation), image)

      # The square starts at x = 19 rather than 20, so it keeps two columns of
      # the red band.
      assert Image.shape(cut) == {61, 61, 4}
      assert [255, 0, 0] == Enum.take(Image.get_pixel!(cut, 1, 30), 3)
    end

    # ImageKit `w-300,h-100,r-80` has 80 x 50 corners; Cloudinary
    # `w_300,h_100,c_fill,r_80` keeps them round, as `r_50` (both measured on
    # the live CDNs, 2026-12-13).
    test ":circle makes elliptical corners past half the shorter side" do
      image = Image.new!(300, 100, color: [0, 0, 255])

      for {circle, alpha} <- [{true, 0}, {false, 255}] do
        operation = %Operations.Rounded{radius: 80, circle: circle}
        {:ok, rounded} = Interpreter.execute(Pipeline.append(Pipeline.new(), operation), image)

        # Inside a round corner of radius 50, outside an 80 x 50 ellipse.
        assert {circle, List.last(Image.get_pixel!(rounded, 40, 4))} == {circle, alpha}
      end

      operation = %Operations.Rounded{radius: 80, circle: true}
      {:ok, rounded} = Interpreter.execute(Pipeline.append(Pipeline.new(), operation), image)
      assert List.last(Image.get_pixel!(rounded, 80, 0)) >= 250
      assert List.last(Image.get_pixel!(rounded, 0, 50)) >= 250
    end

    test ":circle fits the arc to the radius as given" do
      image = Image.new!(100, 60, color: [0, 0, 255])
      operation = %Operations.Rounded{radius: 20, circle: true}
      {:ok, rounded} = Interpreter.execute(Pipeline.append(Pipeline.new(), operation), image)
      {:ok, shape} = Image.rounded(Image.new!(100, 60, color: :white), radius: 20)

      assert Image.to_list(rounded[3]) == Image.to_list(shape[3])
    end

    test ":cut cuts a bordered image back to the size asked for, from the top left" do
      for {sides, border, {width, height}, expected} <- [
            {:width, 10, {320, 81}, {300, 75, 4}},
            {:width, 5, {310, 310}, {300, 299, 4}},
            {:height, 10, {511, 120}, {425, 100, 4}},
            {:both, 10, {320, 120}, {300, 100, 4}},
            {:width, 0, {300, 61}, {300, 61, 4}}
          ] do
        operation = %Operations.Rounded{
          radius: 1,
          circle: true,
          cut: %{border: border, sides: sides}
        }

        image = Image.new!(width, height, color: [0, 0, 255])
        {:ok, cut} = Interpreter.execute(Pipeline.append(Pipeline.new(), operation), image)

        assert {sides, border, Image.shape(cut)} == {sides, border, expected}
      end
    end

    defp circle(radius) do
      operation = %Operations.Rounded{radius: radius, circle: true}
      pipeline = Pipeline.append(Pipeline.new(), operation)
      {:ok, cut} = Interpreter.execute(pipeline, Image.new!(100, 60, color: [0, 0, 255]))
      Image.shape(cut)
    end

    test "keeps a 16-bit image opaque" do
      image =
        Image.new!(60, 40, color: [0, 0, 255])
        |> Image.to_colorspace!(:rgb16)

      for radius <- [5, :max] do
        cut = rounded(radius, image)

        assert List.last(Image.get_pixel!(cut, 30, 20)) == 65_535

        assert List.last(Image.get_pixel!(cut, 0, 0)) == 0
      end
    end
  end

  describe "ReplaceColor" do
    # The left half is grey 60 and the right half grey 200.
    defp two_greys(colorspace) do
      Image.new!(40, 20, color: [60, 60, 60])
      |> Image.Draw.rect!(20, 0, 20, 20, color: [200, 200, 200])
      |> Image.to_colorspace!(colorspace)
    end

    defp replaced(image, operation) do
      pipeline = Pipeline.append(Pipeline.new(), operation)
      assert {:ok, replaced} = Interpreter.execute(pipeline, image)
      for x <- [5, 35], do: Image.get_pixel!(replaced, x, 10)
    end

    test "puts a colour into a greyscale image" do
      for colorspace <- [:bw, :grey16], from <- [:auto, "#3c3c3c"] do
        operation = %Operations.ReplaceColor{to: "#804020", from: from}

        assert {colorspace, from, replaced(two_greys(colorspace), operation)} ==
                 {colorspace, from, [[128, 64, 32], [200, 200, 200]]}
      end
    end

    test "keeps the alpha band of a greyscale image" do
      {:ok, image} = Image.add_alpha(two_greys(:bw), :opaque)
      operation = %Operations.ReplaceColor{to: "#804020", from: "#3c3c3c"}
      assert replaced(image, operation) == [[128, 64, 32, 255], [200, 200, 200, 255]]
    end

    test "does not find a colour in a greyscale image by its grey" do
      # The grey of this green is 60, the left half.
      [grey] = Image.Pixel.to_pixel!(two_greys(:bw), "#005000")
      operation = %Operations.ReplaceColor{to: "#000000", from: "#005000"}

      assert {grey in 40..80, replaced(two_greys(:bw), operation)} ==
               {true, [[60, 60, 60], [200, 200, 200]]}
    end

    test "leaves an 8-bit greyscale image grey when every colour is grey" do
      operation = %Operations.ReplaceColor{to: "#ffffff", from: "#3c3c3c"}
      assert replaced(two_greys(:bw), operation) == [[255], [200]]
    end

    # The left half is green and the right half red.
    defp green_and_red(colorspace) do
      Image.new!(40, 20, color: [60, 120, 40])
      |> Image.Draw.rect!(20, 0, 20, 20, color: [200, 60, 60])
      |> Image.to_colorspace!(colorspace)
    end

    defp assert_shown(image, expected, tolerance) do
      {:ok, shown} = Image.to_colorspace(image, :srgb)

      for {x, color} <- Enum.zip([5, 35], expected),
          {value, wanted} <- Enum.zip(Image.get_pixel!(shown, x, 10), color) do
        assert_in_delta value, wanted, tolerance
      end
    end

    test ":shift moves the colour in every kind of image" do
      operation = %Operations.ReplaceColor{method: :shift, from: "#3c7828", to: "#804020"}
      {:ok, wide} = Image.to_colorspace(green_and_red(:srgb), :p3, [])

      images = [wide | Enum.map([:srgb, :rgb16, :lab, :scrgb], &green_and_red/1)]

      # CMYK cannot hold the two colours exactly.
      for {image, tolerance} <- [{green_and_red(:cmyk), 12} | Enum.map(images, &{&1, 1})] do
        assert {:ok, shifted} = Interpreter.execute(%Pipeline{operations: [operation]}, image)
        assert_shown(shifted, [[128, 64, 32], [200, 60, 60]], tolerance)
      end
    end

    # Cloudinary converts for this effect an image whose profile it keeps
    # otherwise.
    test ":shift converts an image with a profile to sRGB, and :paint does not" do
      {:ok, wide} = Image.to_colorspace(green_and_red(:srgb), :p3, [])

      for {method, kept?} <- [shift: false, paint: true] do
        operation = %Operations.ReplaceColor{method: method, from: "#3c7828", to: "#804020"}

        pipeline = %Pipeline{
          operations: [operation],
          output: %Operations.Format{color_profile: :keep}
        }

        assert {:ok, result} = Interpreter.execute(pipeline, wide)
        assert {method, Image.ICCProfile.required?(result)} == {method, kept?}
      end
    end

    test ":shift keeps the shading, and :paint does not" do
      image =
        Image.new!(40, 20, color: [60, 120, 40])
        |> Image.Draw.rect!(20, 0, 20, 20, color: [68, 128, 48])

      operation = %Operations.ReplaceColor{from: "#3c7828", to: "#804020"}
      assert replaced(image, operation) == [[128, 64, 32], [128, 64, 32]]

      assert [[128, 64, 32], [red, green, blue]] = replaced(image, %{operation | method: :shift})
      assert red > 130 and green > 66 and blue > 34
    end

    # Measured on the live CDN: the threshold squared is the tolerance times
    # the chroma of the colour, for tolerances of 5 to 100 and 13 colours.
    test ":shift reaches further for a larger threshold and a more colourful :from" do
      image = Image.new!(40, 20, color: [140, 130, 100])
      unchanged = [[140, 130, 100], [140, 130, 100]]

      for {from, threshold, changed?} <- [
            {"#908070", 50, true},
            {"#908070", 2, false},
            {"#847f7c", 50, false},
            {"#808080", 100, false},
            {"#908070", 0, false},
            {"#908070", 0.0, false},
            {"#ff0000", 50, false},
            {"#ff0000", 1.0e9, true}
          ] do
        operation = %Operations.ReplaceColor{
          method: :shift,
          from: from,
          to: "#2040c0",
          threshold: threshold
        }

        assert {from, threshold, replaced(image, operation) != unchanged} ==
                 {from, threshold, changed?}
      end
    end

    test ":shift moves every shade of a greyscale image, and gives it the colour" do
      operation = %Operations.ReplaceColor{
        method: :shift,
        from: "#3c3c3c",
        to: "#804020",
        threshold: 1
      }

      for colorspace <- [:bw, :grey16] do
        assert [[128, 64, 32], [255, _green, _blue]] = replaced(two_greys(colorspace), operation)
      end

      assert [[255], [255]] == replaced(two_greys(:bw), %{operation | to: "#ffffff"})
    end

    test ":shift finds the colour itself, and leaves a transparent image as it is" do
      operation = %Operations.ReplaceColor{method: :shift, to: "#804020", threshold: 20}
      image = Image.Draw.rect!(green_and_red(:srgb), 25, 0, 15, 20, color: [240, 240, 240])
      assert [[128, 64, 32], [240, 240, 240]] = replaced(image, operation)

      {:ok, clear} = Image.add_alpha(image, :transparent)
      assert [[60, 120, 40, 0], [240, 240, 240, 0]] = replaced(clear, operation)
    end
  end

  describe "Border" do
    defp border(image, fields) do
      operation =
        struct!(
          %Operations.Border{color: "red", top: 10, right: 10, bottom: 10, left: 10},
          fields
        )

      assert {:ok, bordered} =
               Pipeline.new()
               |> Pipeline.append(operation)
               |> Interpreter.execute(image)

      bordered
    end

    defp blue(width, height) do
      Image.new!(width, height, color: [0, 0, 255])
    end

    test "outside, it enlarges the image" do
      bordered = border(blue(40, 30), [])

      assert Image.shape(bordered) == {60, 50, 3}
      assert Image.get_pixel!(bordered, 9, 25) == [255, 0, 0]
      assert Image.get_pixel!(bordered, 10, 25) == [0, 0, 255]
    end

    test "outside, a translucent colour keeps its opacity around an opaque image" do
      bordered = border(blue(40, 30), color: "#ff000080")

      assert Image.get_pixel!(bordered, 2, 2) == [255, 0, 0, 128]
      assert Image.get_pixel!(bordered, 20, 20) == [0, 0, 255, 255]
    end

    test "inside, it covers the edges and the image keeps its size" do
      bordered = border(blue(40, 30), placement: :inside)

      assert Image.shape(bordered) == {40, 30, 3}
      assert Image.get_pixel!(bordered, 9, 15) == [255, 0, 0]
      assert Image.get_pixel!(bordered, 10, 15) == [0, 0, 255]
      assert Image.get_pixel!(bordered, 29, 19) == [0, 0, 255]
      assert Image.get_pixel!(bordered, 30, 19) == [255, 0, 0]
    end

    # Live imgix renders `border=10,80ff0000` over blue as [188, 0, 187].
    test "inside, a translucent colour is blended over the image as light" do
      bordered = border(blue(40, 30), placement: :inside, color: "#ff000080")

      for {actual, expected} <- Enum.zip(Image.get_pixel!(bordered, 2, 2), [188, 0, 187]) do
        assert_in_delta actual, expected, 1
      end

      assert Image.get_pixel!(bordered, 20, 15) == [0, 0, 255]
    end

    # Live imgix renders the same border over a transparent image so.
    test "inside, a translucent colour is blended as light over a transparent image too" do
      for {alpha, expected} <- [{255, [188, 0, 187, 255]}, {0, [255, 0, 0, 128]}] do
        image = Image.new!(40, 30, color: [0, 0, 255, alpha])
        bordered = border(image, placement: :inside, color: "#ff000080")

        for {actual, expected} <- Enum.zip(Image.get_pixel!(bordered, 2, 2), expected) do
          assert_in_delta actual, expected, 1
        end

        assert Image.get_pixel!(bordered, 20, 15) == [0, 0, 255, alpha]
      end
    end

    test "inside, one that meets itself covers the whole image" do
      bordered = border(blue(40, 18), placement: :inside)

      assert Image.shape(bordered) == {40, 18, 3}
      assert Image.get_pixel!(bordered, 20, 9) == [255, 0, 0]
    end

    test "colours a greyscale or 16-bit image" do
      for colorspace <- [:bw, :grey16, :rgb16], placement <- [:outside, :inside] do
        image = Image.to_colorspace!(blue(40, 30), colorspace)

        pixel =
          image
          |> border(placement: placement)
          |> Image.to_colorspace!(:srgb)
          |> Image.get_pixel!(2, 2)

        assert [255, 0, 0] = Enum.take(pixel, 3)
      end
    end

    test "around rounded corners, it follows them and leaves no gap" do
      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Operations.Rounded{radius: 20})
        |> Pipeline.append(%Operations.Border{
          color: "red",
          top: 10,
          right: 10,
          bottom: 10,
          left: 10,
          radius: 20
        })

      assert {:ok, bordered} = Interpreter.execute(pipeline, blue(100, 80))
      assert Image.shape(bordered) == {120, 100, 4}

      assert List.last(Image.get_pixel!(bordered, 2, 2)) == 0

      # Along the diagonal: border, then image, and opaque all the way.
      assert Image.get_pixel!(bordered, 13, 13) == [255, 0, 0, 255]
      assert Image.get_pixel!(bordered, 20, 20) == [0, 0, 255, 255]

      for offset <- 11..40 do
        assert List.last(Image.get_pixel!(bordered, offset, offset)) >= 254
      end
    end
  end

  describe ":max_pixels" do
    defp run(operation, options \\ @limit) do
      image = Image.open!(@fixture)

      Pipeline.new()
      |> Pipeline.append(operation)
      |> Interpreter.execute(image, options)
    end

    test "refuses a :contain resize that grows past the limit" do
      assert {:error, %Error{tag: :output_too_large, details: details}} =
               run(%Operations.Resize{width: 20_000, height: 20_000, fit: :contain})

      assert %{operation: "Resize", width: 20_000, height: 15_000, max_pixels: 400_000} = details
    end

    test "refuses a :pad resize, which always produces the target box" do
      assert {:error, %Error{tag: :output_too_large, details: %{width: 3000, height: 3000}}} =
               run(%Operations.Resize{width: 3000, height: 3000, fit: :pad})
    end

    test "refuses padded resizes by their canvas, and :scale_up by its enlarged size" do
      for fit <- [:pad_scale_down, :pad_unscaled, :pad_extract, :scale_up] do
        assert {:error, %Error{tag: :output_too_large}} =
                 run(%Operations.Resize{width: 3000, height: 3000, fit: fit})
      end
    end

    test "allows :scale_up of an image larger than the box, which keeps its size" do
      assert {:ok, _image} = run(%Operations.Resize{width: 10, height: 10, fit: :scale_up})
    end

    test "refuses :cover and :squeeze resizes past the limit" do
      for fit <- [:cover, :squeeze] do
        assert {:error, %Error{tag: :output_too_large}} =
                 run(%Operations.Resize{width: 1000, height: 1000, fit: fit})
      end
    end

    test "refuses a width-only resize whose inferred height takes it past the limit" do
      assert {:error, %Error{tag: :output_too_large, details: %{height: 1500}}} =
               run(%Operations.Resize{width: 2000})
    end

    test "counts the device pixel ratio" do
      assert {:error, %Error{tag: :output_too_large, details: %{width: 1200, height: 900}}} =
               run(%Operations.Resize{width: 400, height: 300, dpr: 3})
    end

    test "refuses a relative or decimal size past the limit" do
      huge = {:relative, 999_999_999, :nearest}

      for resize <- [
            %Operations.Resize{width: {:relative, 4, :down}},
            %Operations.Resize{width: huge, height: huge, fit: :squeeze},
            %Operations.Resize{width: {:relative, 1, :nearest}, dpr: 2.5}
          ] do
        assert {:error, %Error{tag: :output_too_large}} = run(resize)
      end
    end

    test "refuses a percentage resize past the limit" do
      assert {:error, %Error{tag: :output_too_large}} = run(%Operations.Resize{size_pct: 300})
    end

    test "allows a :contain resize that fits the limit" do
      assert {:ok, resized} = run(%Operations.Resize{width: 700, height: 700, fit: :contain})
      assert Image.width(resized) * Image.height(resized) <= 400_000
    end

    test "allows :scale_down and :crop with a huge box, since neither upscales" do
      for fit <- [:scale_down, :crop] do
        assert {:ok, resized} = run(%Operations.Resize{width: 20_000, height: 20_000, fit: fit})
        assert Image.width(resized) <= 640
      end
    end

    test "never refuses an operation that keeps or reduces the size of a source over the limit" do
      small = [max_pixels: 100_000]

      assert {:ok, _} = run(%Operations.Blur{sigma: 2.0}, small)
      assert {:ok, resized} = run(%Operations.Resize{width: 200, height: 200}, small)
      assert Image.width(resized) == 200
    end

    test "refuses a side longer than libvips takes, with no :max_pixels" do
      for options <- [[], [max_pixels: 100_000_000]] do
        assert {:error, %Error{tag: :output_too_large, details: %{max_side: 10_000_000}}} =
                 run(%Operations.Resize{width: 20_000_000, height: 1, fit: :squeeze}, options)
      end
    end

    test "allows a fit that never enlarges with a box larger than libvips takes" do
      for fit <- [:scale_down, :crop],
          {width, height} <- [{999_999_999, 999_999_999}, {999_999_999, nil}, {nil, 999_999_999}] do
        assert {:ok, resized} = run(%Operations.Resize{width: width, height: height, fit: fit})
        assert {Image.width(resized), Image.height(resized)} == {640, 480}
      end
    end

    test "refuses a border that grows past the limit" do
      border = %Operations.Border{color: "#000000", top: 200, right: 200, bottom: 200, left: 200}

      assert {:error,
              %Error{tag: :output_too_large, details: %{operation: "Border", width: 1040}}} =
               run(border)
    end

    test "refuses an arbitrary rotation whose bounding box exceeds the limit" do
      assert {:error, %Error{tag: :output_too_large, details: %{operation: "Rotate"}}} =
               run(%Operations.Rotate{angle: 45})
    end

    test "allows a quarter-turn rotation, which only swaps the dimensions" do
      assert {:ok, rotated} = run(%Operations.Rotate{angle: 90})
      assert {Image.width(rotated), Image.height(rotated)} == {480, 640}
    end

    test "refuses an overlay sized past the limit before resizing it" do
      watermark = Path.expand("../../../fixtures/images/watermark.png", __DIR__)

      layer = %Operations.Draw.Layer{
        source: Image.Plug.Source.hosted("a", "b.png"),
        width: 2000,
        height: 2000
      }

      options = Keyword.put(@limit, :resolve_layer_source, fn _ -> Image.open(watermark) end)

      assert {:error, %Error{tag: :output_too_large, details: %{operation: "Draw"}}} =
               run(%Operations.Draw{layers: [layer]}, options)
    end

    # watermark.png is 100x50, so 2000 wide is 2000x1000.
    test "refuses an overlay whose other side follows from its aspect ratio" do
      watermark = Path.expand("../../../fixtures/images/watermark.png", __DIR__)
      options = Keyword.put(@limit, :resolve_layer_source, fn _ -> Image.open(watermark) end)

      layer = %Operations.Draw.Layer{
        source: Image.Plug.Source.hosted("a", "b.png"),
        width: 2000,
        fit: :contain
      }

      assert {:error, %Error{tag: :output_too_large, details: %{width: 2000, height: 1000}}} =
               run(%Operations.Draw{layers: [layer]}, options)

      assert {:ok, _image} =
               run(%Operations.Draw{layers: [%{layer | fit: :scale_down}]}, options)
    end

    test "applies no limit when :max_pixels is not given" do
      assert {:ok, resized} = run(%Operations.Resize{width: 2000, height: 2000}, [])
      assert Image.width(resized) == 2000
    end
  end

  describe "Resize with upscale?: false" do
    # The fixture is 640×480.
    defp run_without_upscale(resize, options \\ []) do
      image = Image.open!(@fixture)

      Pipeline.new()
      |> Pipeline.append(%{resize | upscale?: false})
      |> Interpreter.execute(image, options)
    end

    test "a fit-within box larger than the image returns the image at its own size" do
      assert {:ok, resized} =
               run_without_upscale(%Operations.Resize{width: 2000, height: 2000, fit: :contain})

      assert {Image.width(resized), Image.height(resized)} == {640, 480}
    end

    test "a fit-within box smaller than the image still scales down" do
      assert {:ok, resized} =
               run_without_upscale(%Operations.Resize{width: 320, height: 320, fit: :contain})

      assert {Image.width(resized), Image.height(resized)} == {320, 240}
    end

    test "a huge fit-within box is not refused by :max_pixels" do
      assert {:ok, resized} =
               run_without_upscale(
                 %Operations.Resize{width: 100_000, height: 100_000, fit: :contain},
                 max_pixels: 400_000
               )

      assert Image.width(resized) == 640
    end

    test "refuses a width, height or exact size larger than the image" do
      for resize <- [
            %Operations.Resize{width: 1000},
            %Operations.Resize{height: 600},
            %Operations.Resize{width: 700, height: 400, fit: :squeeze},
            %Operations.Resize{width: 600, height: 500, fit: :squeeze},
            %Operations.Resize{width: 700, height: 300, fit: :cover},
            %Operations.Resize{size_pct: 150}
          ] do
        assert {:error, %Error{tag: :invalid_option}} = run_without_upscale(resize),
               inspect(resize)
      end
    end

    test "allows a size equal to or smaller than the image" do
      assert {:ok, same} = run_without_upscale(%Operations.Resize{width: 640})
      assert {Image.width(same), Image.height(same)} == {640, 480}

      assert {:ok, squeezed} =
               run_without_upscale(%Operations.Resize{width: 600, height: 300, fit: :squeeze})

      assert {Image.width(squeezed), Image.height(squeezed)} == {600, 300}

      assert {:ok, halved} = run_without_upscale(%Operations.Resize{size_pct: 50})
      assert Image.width(halved) == 320
    end

    test "judges the size against the input to the resize, not the source" do
      image = Image.open!(@fixture)

      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Operations.Crop{x: 0, y: 0, width: 200, height: 200, units: :pixels})
        |> Pipeline.append(%Operations.Resize{width: 300, upscale?: false})

      assert {:error, %Error{tag: :invalid_option}} = Interpreter.execute(pipeline, image, [])
    end

    test "upscale?: true still upscales" do
      assert {:ok, resized} = run(%Operations.Resize{width: 1000}, [])
      assert Image.width(resized) == 1000
    end
  end

  describe "Resize with largest?" do
    # The fixture is 640×480.
    defp run_largest(upscale?, options) do
      Pipeline.new()
      |> Pipeline.append(%Operations.Resize{largest?: true, upscale?: upscale?})
      |> Interpreter.execute(Image.open!(@fixture), options)
    end

    test "leaves an image within the limits as it is" do
      image = Image.open!(@fixture)

      for options <- [[max_pixels: 25_000_000], []] do
        assert {:ok, result} = run_largest(false, options)
        assert {:ok, +0.0, _image} = Image.compare(result, image)
      end
    end

    test "scales an image down to :max_pixels, with or without upscale?" do
      for upscale? <- [false, true] do
        assert {:ok, result} = run_largest(upscale?, max_pixels: 100_000)
        assert {Image.width(result), Image.height(result)} == {365, 273}
      end
    end

    test "with upscale? scales the image up to :max_pixels" do
      assert {:ok, result} = run_largest(true, max_pixels: 1_000_000)
      assert {Image.width(result), Image.height(result)} == {1154, 866}
    end

    test "keeps a side within what the output format takes" do
      assert {:ok, result} = run_largest(true, max_pixels: 400_000_000, output_format: :webp)
      assert max(Image.width(result), Image.height(result)) == 16_383
    end
  end

  describe "Crop" do
    test "units: :square cuts the largest square, centred" do
      image = Image.open!(@landscape)
      side = min(Image.width(image), Image.height(image))

      assert {:ok, square} =
               Interpreter.execute(
                 %Pipeline{operations: [%Operations.Crop{units: :square}]},
                 image
               )

      {:ok, expected} = Image.crop(image, div(Image.width(image) - side, 2), 0, side, side)
      assert {:ok, +0.0, _image} = Image.compare(square, expected)
    end

    test "a region outside the image, or with no pixels, is an error" do
      image = Image.open!(@fixture)

      for crop <- [
            %Operations.Crop{x: 640, y: 0, width: 10, height: 10},
            %Operations.Crop{x: 0, y: 480, width: 10, height: 10},
            %Operations.Crop{x: 100, y: 0, width: 10, height: 10, units: :percent},
            %Operations.Crop{x: 0, y: 0, width: 0.1, height: 10, units: :percent}
          ] do
        assert {:error, %Image.Plug.Error{tag: :invalid_option}} =
                 Interpreter.execute(%Pipeline{operations: [crop]}, image)
      end
    end

    test "a region that runs past an edge is cut short there" do
      image = Image.open!(@fixture)
      crop = %Operations.Crop{x: 600, y: 400, width: 100, height: 100}
      assert {:ok, cut} = Interpreter.execute(%Pipeline{operations: [crop]}, image)
      assert {40, 80} == {Image.width(cut), Image.height(cut)}
    end
  end

  describe "animation" do
    alias Image.Plug.Pipeline.Frames

    # Twelve frames of 400x400.
    defp animation do
      Image.open!(@animated, pages: :all)
    end

    defp cover(width, height) do
      Pipeline.append(Pipeline.new(), %Operations.Resize{
        width: width,
        height: height,
        fit: :cover
      })
    end

    # Two white frames of 20x20, with a black square of 4 and then of 6.
    defp squares do
      {:ok, strip} = Image.new(20, 40, color: :white)
      {:ok, strip} = Image.Draw.rect(strip, 8, 8, 4, 4, color: :black)
      {:ok, strip} = Image.Draw.rect(strip, 7, 27, 6, 6, color: :black)

      {:ok, strip} =
        Image.mutate(strip, fn image ->
          with :ok <- Vix.Vips.MutableImage.set(image, "n-pages", :gint, 2) do
            Vix.Vips.MutableImage.set(image, "page-height", :gint, 20)
          end
        end)

      strip
    end

    test "runs the pipeline on every frame and keeps the timing" do
      image = animation()
      {:ok, delay} = Vix.Vips.Image.header_value(image, "delay")

      assert {:ok, result} = Interpreter.execute(cover(100, 60), image)
      assert Image.shape(result) == {100, 720, 4}
      assert Frames.frame_height(result) == 60
      assert {:ok, ^delay} = Vix.Vips.Image.header_value(result, "delay")
    end

    test "turns each frame, not the strip of frames" do
      pipeline = Pipeline.append(cover(100, 60), %Operations.Rotate{angle: 90})

      assert {:ok, result} = Interpreter.execute(pipeline, animation())
      assert Image.shape(result) == {60, 1200, 4}
      assert Frames.frame_height(result) == 100
    end

    test "counts every frame against :max_pixels" do
      assert {:ok, _result} = Interpreter.execute(cover(100, 60), animation(), max_pixels: 72_000)

      assert {:error, %Error{tag: :output_too_large}} =
               Interpreter.execute(cover(100, 60), animation(), max_pixels: 71_000)
    end

    test "serves the first frame when the frames come out different sizes" do
      pipeline = Pipeline.append(Pipeline.new(), %Operations.Trim{mode: :border})

      assert {:ok, result} = Interpreter.execute(pipeline, squares())
      assert Image.shape(result) == {4, 4, 3}
      refute Frames.animated?(result)
    end
  end
end
