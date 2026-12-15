defmodule Image.Plug.Provider.Imgix.OptionsTest do
  use ExUnit.Case, async: true
  doctest Image.Plug.Provider.Imgix.Options

  alias Image.Plug.{Error, Pipeline}
  alias Image.Plug.Pipeline.{Interpreter, Normaliser, Operations}
  alias Image.Plug.Provider.Imgix.Options

  @landscape Path.expand("../../../../fixtures/images/landscape.jpg", __DIR__)

  describe "sizing" do
    test "w + h" do
      assert {:ok, %Pipeline{operations: [%Operations.Resize{width: 200, height: 100}]}} =
               Options.parse("w=200&h=100")
    end

    test "fit values map to canonical IR atoms" do
      mapping = [
        {"clip", :contain},
        {"clamp", :pad_extend},
        {"crop", :cover},
        {"fill", :pad},
        {"fillmax", :pad_scale_down},
        {"max", :scale_down},
        {"min", :aspect_crop},
        {"scale", :squeeze}
      ]

      # `fill=solid` makes fill and fillmax pad; without it, or a colour,
      # imgix does not pad them at all.
      for {wire, atom} <- mapping do
        assert {:ok, %Pipeline{operations: [%Operations.Resize{fit: ^atom}]}} =
                 Options.parse("w=100&fit=#{wire}&fill=solid")
      end
    end

    test "a padded image is rounded up, with a spare row of padding first" do
      for fit <- ["fill", "fillmax"] do
        assert {:ok, %Pipeline{operations: [resize]}} =
                 Options.parse("w=100&h=90&crop=top&fill=solid&fit=" <> fit)

        assert %Operations.Resize{gravity: :north, rounding: :up} = resize
        assert {resize.x_position, resize.y_position} == {{:center, 0}, {:center_up, 0}}

        assert {:ok, %Pipeline{operations: [%Operations.Resize{rounding: :nearest}]}} =
                 Options.parse("w=100&fill=solid&fit=" <> fit)
      end
    end

    test "a crop centred across the image has its spare column after it" do
      for options <- [
            "fit=crop&w=101&h=200",
            "fit=crop&crop=top&w=9&h=9",
            "fit=crop&crop=faces&w=9"
          ] do
        assert {:ok, %Pipeline{operations: [resize]}} = Options.parse(options)
        assert {options, resize.x_position} == {options, {:center_down, 0}}
      end

      for options <- [
            "fit=crop&crop=left&w=9&h=9",
            "fit=crop&crop=entropy&w=9&h=9",
            "fit=clip&w=9"
          ] do
        assert {:ok, %Pipeline{operations: [resize]}} = Options.parse(options)
        assert {options, resize.x_position} == {options, {:center, 0}}
      end
    end

    test "rot turns the image before a fit that fills the rest of the box" do
      for {fit, before?} <- [{"fill", true}, {"fillmax", true}, {"clamp", true}, {"max", false}] do
        assert {:ok, %Pipeline{operations: operations}} =
                 Options.parse("w=100&h=90&rot=90&fill=solid&fit=" <> fit)

        assert %Operations.Rotate{zoom: true, before_resize: ^before?} =
                 Enum.find(operations, &is_struct(&1, Operations.Rotate))
      end
    end

    test "crop is a list in any order and case, and faces falls back to the rest" do
      for {crop, gravity, fallback} <- [
            {"top", :north, :center},
            {"TOP", :north, :center},
            {"left,top", :north_west, :center},
            {"top,left", :north_west, :center},
            {"right,bottom", :south_east, :center},
            {"top,bottom", :north, :center},
            {"left,right", :west, :center},
            {"entropy,top", :auto, :center},
            {"edges", :auto, :center},
            {"faces", :face, :center},
            {"faces,", :face, :center},
            {"faces,top", :face, :north},
            {"top,faces", :face, :north},
            {"faces,left,top", :face, :north_west},
            {"faces,entropy", :face, :auto},
            {"faces,focalpoint", :face, :center}
          ] do
        assert {:ok, %Pipeline{operations: [resize]}} =
                 Options.parse("w=100&h=90&fit=crop&crop=" <> crop)

        assert {crop, resize.gravity, resize.face_fallback} == {crop, gravity, fallback}
      end
    end

    test "crop=faces,focalpoint falls back to the focal point" do
      assert {:ok, %Pipeline{operations: [resize]}} =
               Options.parse("w=100&h=90&fit=crop&crop=faces,focalpoint&fp-x=0.25&fp-y=0.75")

      assert {resize.gravity, resize.face_fallback} == {:face, {:focal, 0.25, 0.75}}
    end

    test "fit=facearea crops to the face, and falls back to crop" do
      for {query, fallback} <- [
            {"fit=facearea", :center},
            {"fit=facearea&crop=top", :north},
            {"fit=facearea&crop=faces,bottom", :south}
          ] do
        assert {:ok, %Pipeline{operations: [resize]}} = Options.parse("w=100&h=90&" <> query)

        assert {query, resize.fit, resize.gravity, resize.face_fallback} ==
                 {query, :cover, :face, fallback}
      end
    end

    test "a crop value that is not one is an invalid option" do
      for crop <- ["bogus", "faces,bogus", "center"] do
        result = Options.parse("w=100&h=90&fit=crop&crop=" <> crop)
        assert {^crop, {:error, %Error{tag: :invalid_option}}} = {crop, result}
      end
    end

    test "crop=focalpoint with fp-x/fp-y centres the crop on the point" do
      assert {:ok, %Pipeline{operations: [%Operations.Resize{gravity: {:focal, +0.25, +0.75}}]}} =
               Options.parse("w=100&fit=crop&crop=focalpoint&fp-x=0.25&fp-y=0.75")
    end

    test "fp-x and fp-y place a crop by the slack without crop=focalpoint" do
      for {query, gravity} <- [
            {"fp-y=0.2", {:xy, 0.5, 0.2}},
            {"fp-x=0.2&fp-y=0.9", {:xy, 0.2, 0.9}},
            {"crop=top&fp-y=1", {:xy, 0.5, 1.0}},
            {"crop=left&fp-y=0.2", {:xy, 0.0, 0.2}},
            {"crop=bottom,right&fp-x=0.3", {:xy, 0.3, 1.0}}
          ] do
        {:ok, %Pipeline{operations: [resize]}} = Options.parse("w=100&h=90&fit=crop&" <> query)
        assert {query, resize.gravity} == {query, gravity}
      end
    end

    test "crop=faces falls back to the slack placed by fp-x and fp-y" do
      {:ok, %Pipeline{operations: [resize]}} =
        Options.parse("w=100&h=90&fit=crop&crop=faces&fp-x=0")

      assert {resize.gravity, resize.face_fallback} == {:face, {:xy, 0.0, 0.5}}
    end

    test "crop=focalpoint takes 0.5 for a missing fp-x or fp-y" do
      {:ok, %Pipeline{operations: [resize]}} =
        Options.parse("w=100&h=90&fit=crop&crop=focalpoint&fp-y=0.2")

      assert resize.gravity == {:focal, 0.5, 0.2}
    end

    test "a focal point outside 0 to 1 is at the nearest edge" do
      {:ok, %Pipeline{operations: [resize]}} =
        Options.parse("w=100&h=90&fit=crop&crop=focalpoint&fp-x=7&fp-y=-3")

      assert resize.gravity == {:focal, 1.0, 0.0}
    end

    test "a point crop rounds a half pixel back across the image and on down it" do
      source = Image.crop!(Image.open!(@landscape), 0, 0, 400, 192)

      # 400 * 0.25125 - 50 is 50.5, cut at 50; 192 * 0.3671875 - 50 is 20.5,
      # cut at 21 (measured on the live CDN, 2026-12-13).
      for {query, {left, top, width, height}} <- [
            {"w=100&h=192&fp-x=0.25125", {50, 0, 100, 192}},
            {"w=100&h=192&fp-x=0.2525", {51, 0, 100, 192}},
            {"w=400&h=100&fp-y=0.3671875", {0, 21, 400, 100}}
          ] do
        {:ok, pipeline} = Options.parse("fit=crop&crop=focalpoint&" <> query)
        {:ok, pipeline} = Normaliser.normalise(pipeline)
        {:ok, cropped} = Interpreter.execute(pipeline, source)
        expected = Image.crop!(source, left, top, width, height)

        assert {query, Image.shape(cropped)} == {query, Image.shape(expected)}
        assert {^query, {:ok, +0.0, _}} = {query, Image.compare(cropped, expected)}
      end
    end

    test "a box with a side past 16384 is scaled down to it, both sides by one factor" do
      source = Image.new!(2560, 1920)

      # Measured on the live CDN, 2026-12-13, with a 2560x1920 source.
      for {query, size} <- [
            {"w=200&h=16385", {200, 150}},
            {"w=200&h=20000", {164, 123}},
            {"w=200&h=40000", {82, 61}},
            {"w=20000&h=200", {218, 164}},
            {"w=200&h=10000&dpr=2", {328, 246}},
            {"w=0.5&h=20000", {1049, 786}},
            {"fit=max&w=200&h=20000", {164, 123}},
            {"fit=crop&w=200&h=20000", {164, 16_384}},
            {"fit=crop&w=200&h=16385", {200, 16_384}},
            {"fit=min&w=200&h=20000", {19, 1920}}
          ] do
        {:ok, pipeline} = Options.parse(query)
        {:ok, pipeline} = Normaliser.normalise(pipeline)
        {:ok, resized} = Interpreter.execute(pipeline, source)

        assert {query, {Image.width(resized), Image.height(resized)}} == {query, size}
      end
    end

    test "a side given alone is capped at 16384 with the side that follows from it" do
      for query <- ["h=16384", "h=20000", "w=99999"] do
        {:ok, %Pipeline{operations: [resize]}} = Options.parse(query)

        assert {query, Interpreter.scaled_size(resize, {2560, 1920})} ==
                 {query, {:ok, {16_384, 12_288}}}
      end
    end

    test "crop=top maps to gravity :north" do
      assert {:ok, %Pipeline{operations: [%Operations.Resize{gravity: :north}]}} =
               Options.parse("w=100&fit=crop&crop=top")
    end

    test "dpr is capped at 5" do
      assert {:ok, %Pipeline{operations: [%Operations.Resize{dpr: 5}]}} =
               Options.parse("w=100&dpr=10")
    end

    # Measured on the live CDN, 2026-12-13.
    test "ch=dpr takes a positive DPR hint up to 8 in place of dpr, and varies on DPR" do
      for {query, hint, dpr} <- [
            {"w=100&ch=dpr", "2", 2},
            {"w=100&ch=dpr", " 1.37 ", 1.37},
            {"w=100&ch=dpr", "20", 8},
            {"w=100&ch=DPR,bogus", "2", 2},
            {"w=100&ch=dpr&dpr=3", "2", 2},
            {"w=100&ch=dpr&dpr=3", nil, 3},
            {"w=100&ch=dpr&dpr=3", "abc", 3},
            {"w=100&ch=dpr&dpr=3", "0", 3}
          ] do
        assert {:ok, %Pipeline{operations: [%Operations.Resize{dpr: ^dpr}], vary: ["DPR"]}} =
                 Options.parse(query, client_dpr: hint)
      end

      assert {:ok, %Pipeline{vary: []}} = Options.parse("w=100&dpr=2", client_dpr: "3")
    end

    # Measured on the live CDN, 2026-12-13.
    test "ch=width takes a whole-number Width hint in place of w, not scaled by dpr" do
      for {query, hint, width, dpr} <- [
            {"w=100&ch=width", "300", 300.0, 1},
            {"ch=width", "300", 300.0, 1},
            {"w=0.5&ch=width", " 0300 ", 300.0, 1},
            {"w=100&dpr=2&ch=width", "300", 150.0, 2},
            {"w=100&ch=width", "1", {:relative, 1, :nearest}, 1},
            {"w=100&ch=width", "300.7", 100, 1},
            {"w=100&ch=width", "+300", 100, 1},
            {"w=100&ch=width", "-5", 100, 1},
            {"w=100&ch=width", "0", 100, 1},
            {"w=100&ch=width", nil, 100, 1}
          ] do
        assert {:ok,
                %Pipeline{
                  operations: [%Operations.Resize{width: ^width, dpr: ^dpr}],
                  vary: ["Width"]
                }} = Options.parse(query, client_width: hint)
      end

      assert {:ok, %Pipeline{operations: [%Operations.Resize{width: nil, height: 100}]}} =
               Options.parse("h=100&ch=width", client_width: "300")
    end

    test "ch=save-data with Save-Data: on is auto=compress, and ch varies in its order" do
      {:ok, compressed} = Options.parse("w=100&auto=compress")

      assert {:ok, %Pipeline{output: output, vary: ["Save-Data", "DPR"]}} =
               Options.parse("w=100&ch=Save-Data,DPR", save_data: "on")

      assert output == compressed.output

      for value <- ["ON", "1", nil] do
        assert {:ok, %Pipeline{output: %Operations.Format{compress_png: false}}} =
                 Options.parse("w=100&ch=save-data", save_data: value)
      end
    end

    test "dpr may be a decimal" do
      for {value, dpr} <- [{"1.5", 1.5}, {"2.0", 2}, {"0.75", 0.75}, {"4.5", 4.5}, {"2.", 2}] do
        assert {:ok, %Pipeline{operations: [%Operations.Resize{dpr: ^dpr}]}} =
                 Options.parse("w=100&dpr=" <> value)
      end

      for value <- ["", "0", "-1", "abc", "1e1", "1.5.5"] do
        assert {:error, %Error{tag: :invalid_option}} = Options.parse("w=100&dpr=" <> value)
      end
    end

    test "a side up to 1 is relative to the image" do
      for {value, side} <- [
            {"0.5", {:relative, 0.5, :nearest}},
            {"1", {:relative, 1, :nearest}},
            {"1.0", {:relative, 1, :nearest}},
            {"100.5", 100.5}
          ] do
        assert {:ok, %Pipeline{operations: [%Operations.Resize{width: ^side}]}} =
                 Options.parse("w=" <> value)

        assert {:ok, %Pipeline{operations: [%Operations.Resize{height: ^side}]}} =
                 Options.parse("h=" <> value)
      end

      for value <- ["", "0", "0.0", "-0.5", "abc", "1e2e1"] do
        assert {:error, %Error{tag: :invalid_option}} = Options.parse("w=" <> value)
      end
    end
  end

  describe "format" do
    test "fm=jpg/png/webp/avif/jxl/gif" do
      mapping = [
        {"jpg", :jpeg},
        {"png", :png},
        {"webp", :webp},
        {"avif", :avif},
        {"jxl", :jxl},
        {"gif", :gif}
      ]

      for {wire, atom} <- mapping do
        assert {:ok, %Pipeline{output: %Operations.Format{type: ^atom}}} =
                 Options.parse("fm=#{wire}")
      end
    end

    # Measured on the live CDN, 2026-12-13.
    test "fm is read in any case, an unknown one is ignored, and one not encoded is refused" do
      assert {:ok, %Pipeline{output: %Operations.Format{type: :png}}} = Options.parse("fm=PNG")
      assert {:ok, %Pipeline{output: %Operations.Format{type: :gif}}} = Options.parse("fm=GIF")
      assert {:ok, default} = Options.parse("w=10")
      assert {:ok, ignored} = Options.parse("w=10&fm=bogus")
      assert ignored.output == default.output

      for fm <- ["jp2", "json", "mp4", "JXR"] do
        assert {:error, %Error{tag: :unsupported_option}} = Options.parse("fm=" <> fm)
      end
    end

    test "a JPEG is progressive above 128 × 128 pixels, and fm=pjpg at any size" do
      for options <- ["", "fm=jpg", "fm=jpeg", "auto=format"] do
        assert {:ok, %Pipeline{output: %Operations.Format{progressive: {:above_pixels, 16_384}}}} =
                 Options.parse(options)
      end

      assert {:ok, %Pipeline{output: %Operations.Format{type: :jpeg, progressive: true}}} =
               Options.parse("fm=pjpg")
    end

    # The live CDN never chooses JPEG XL, though `fm=jxl` writes it
    # (measured 2026-12-15).
    test "auto=format sets type to :auto, choosing AVIF or WebP" do
      assert {:ok, %Pipeline{output: %Operations.Format{type: :auto, auto_types: [:avif, :webp]}}} =
               Options.parse("auto=format")
    end

    test "auto=format,compress sets type and compression" do
      assert {:ok, %Pipeline{output: %Operations.Format{type: :auto, compression: :fast}}} =
               Options.parse("auto=format,compress")
    end

    # Measured on the live CDN, 2026-12-13.
    test "auto=compress writes quality 45 unless q is given, and compresses a PNG" do
      assert {:ok, %Pipeline{output: %Operations.Format{quality: 45, compress_png: true}}} =
               Options.parse("auto=compress")

      assert {:ok, %Pipeline{output: %Operations.Format{quality: 90, compress_png: true}}} =
               Options.parse("auto=compress&q=90")
    end

    test "auto=enhance emits an Enhance operation" do
      assert {:ok, %Pipeline{operations: [%Operations.Enhance{}]}} = Options.parse("auto=enhance")
    end

    test "q in 1..100" do
      assert {:ok, %Pipeline{output: %Operations.Format{quality: 85}}} = Options.parse("q=85")
    end

    test "q out of range errors :invalid_option" do
      assert {:error, %Error{tag: :invalid_option}} = Options.parse("q=150")
    end
  end

  describe "effects" do
    # Measured on assets.imgix.net, 2026-12-12.
    test "px is a block of up to 100 pixels that grows with dpr" do
      for {query, block} <- [
            {"px=20", 20.0},
            {"px=2.5", 2.5},
            {"px=100", 100.0},
            {"px=101", 100.0},
            {"px=1e300", 100.0},
            {"w=300&dpr=2&px=10", 20.0},
            {"px=80&dpr=2&w=300", 160.0},
            {"w=300&dpr=2&px=0.6", 1.2}
          ] do
        assert {:ok, %Pipeline{operations: operations}} = Options.parse(query)

        assert %Operations.Pixelate{scale: scale} =
                 Enum.find(operations, &is_struct(&1, Operations.Pixelate))

        assert_in_delta 1 / scale, block, 0.0001
      end
    end

    # Measured on assets.imgix.net, 2026-12-13: blocks of exactly the size
    # from the top left, each the colour between the pixels at its centre.
    test "px makes exact blocks from the top left, each the colour at its centre" do
      {:ok, ramp} = Image.Math.add(Vix.Vips.Operation.xyz!(50, 30)[0], 0)
      {:ok, ramp} = Image.cast(ramp, {:u, 8})
      {:ok, pipeline} = Options.parse("px=20")
      assert %Operations.Pixelate{method: :center} = hd(pipeline.operations)
      {:ok, pipeline} = Image.Plug.Pipeline.Normaliser.normalise(pipeline)
      {:ok, blocks} = Interpreter.execute(pipeline, ramp)

      assert Image.shape(blocks) == {50, 30, 1}

      # Blocks start at 0, 20 and 40; the last one is cut short, and its
      # centre, at 49.5, is read from the last column.
      for {x, value} <- [{0, 10}, {19, 10}, {20, 30}, {39, 30}, {40, 49}, {49, 49}] do
        assert {x, Image.get_pixel!(blocks, x, 25)} == {x, [value]}
      end
    end

    test "px of 1 or less does nothing, and text is refused" do
      for query <- ["px=1", "px=0.7", "px=0", "px=-5", "w=300&dpr=5&px=0"] do
        {:ok, pipeline} = Options.parse(query)

        {:ok, %Pipeline{operations: operations}} =
          Image.Plug.Pipeline.Normaliser.normalise(pipeline)

        refute Enum.any?(operations, &is_struct(&1, Operations.Pixelate))
      end

      for value <- ["abc", "5px", ""] do
        assert {:error, %Error{tag: :invalid_option}} = Options.parse("px=#{value}")
      end
    end

    # Measured on assets.imgix.net, 2026-12-12: a gaussian of sigma n / 10
    # over linear light, with the image mirrored at its edges.
    test "blur=<n> is a full gaussian of sigma n / 10 in linear light" do
      for {value, sigma} <- [{"10", 1.0}, {"10.5", 1.05}, {"500", 50.0}, {"1000", 100.0}] do
        assert {:ok, %Pipeline{operations: [blur]}} = Options.parse("blur=#{value}")
        assert %Operations.Blur{mask: :full, light: :linear, edges: :mirror} = blur
        assert_in_delta blur.sigma, sigma, 0.1
      end
    end

    test "blur does nothing up to 6" do
      for value <- ["0", "1", "6"] do
        assert {:ok, %Pipeline{operations: [%Operations.Blur{sigma: +0.0}]}} =
                 Options.parse("blur=#{value}")
      end
    end

    # The mask reaches 400 pixels at most, which at sigma 200 spreads as
    # much as a full gaussian of 176.
    test "blur over about 1250 allows for the limited reach, and stops at 2000" do
      for value <- ["2000", "5000", "1e300"] do
        assert {:ok, %Pipeline{operations: [%Operations.Blur{sigma: sigma}]}} =
                 Options.parse("blur=#{value}")

        assert_in_delta sigma, 175.9, 0.1
      end
    end

    test "blur refuses what is not a number of 0 or more" do
      for value <- ["-1", "soft", "", "5px", "1e999"] do
        assert {:error, %Error{tag: :invalid_option}} = Options.parse("blur=#{value}")
      end
    end

    test "sharp=N adds N / 50 times the difference, in linear light, keeping the opacity" do
      for {value, amount} <- [
            {"50", 1.0},
            {"20.5", 0.41},
            {"200", 4.0},
            {"9999999", 1000.0},
            {"-50", -1.0},
            {"-9999999", -1000.0}
          ] do
        assert {:ok, %Pipeline{operations: [operation]}} = Options.parse("sharp=#{value}")

        assert %Operations.Sharpen{
                 method: :unsharp_mask,
                 sigma: 1.7,
                 light: :linear,
                 alpha: :keep
               } = operation

        assert_in_delta operation.amount, amount, 1.0e-9
      end

      assert {:error, _} = Options.parse("sharp=abc")
    end

    test "a negative sharp blurs, and sharp=-50 is the average of sigma 1.7" do
      source = Image.thumbnail!(Image.open!(@landscape), 200)
      {:ok, pipeline} = Options.parse("sharp=-50")
      {:ok, pipeline} = Normaliser.normalise(pipeline)
      {:ok, blurred} = Interpreter.execute(pipeline, source)

      {:ok, average} =
        Image.with_colorspace(source, :scrgb, fn image ->
          Image.unsharp_mask(image, sigma: 1.7, amount: -1, alpha: :keep)
        end)

      assert {:ok, +0.0, _} = Image.compare(blurred, average)
      assert {:ok, difference, _} = Image.compare(blurred, source)
      assert difference > 0.01
    end

    test "bri/con/sat/gam map to 1.0 + N/100 multipliers" do
      assert {:ok,
              %Pipeline{
                operations: [
                  %Operations.Adjust{
                    method: :display_p3,
                    brightness: +1.2,
                    contrast: +1.1,
                    saturation: +0.5,
                    gamma: +0.9
                  }
                ]
              }} = Options.parse("bri=20&con=10&sat=-50&gam=-10")
    end

    test "bri/con/sat/gam take decimals and go beyond -100..100, as on the live CDN" do
      for {options, field, strength} <- [
            {"bri=200", :brightness, 3.0},
            {"con=12.5", :contrast, 1.125},
            {"sat=-150", :saturation, -0.5},
            {"gam=1e300", :gamma, 1 + 999_999_999 / 100}
          ] do
        assert {:ok, %Pipeline{operations: [adjust]}} = Options.parse(options)
        assert Map.fetch!(adjust, field) == strength
      end

      for value <- ["abc", "20x", ""] do
        assert {:error, %Error{tag: :invalid_option}} = Options.parse("bri=#{value}")
      end
    end

    test "bg adds # if missing and emits Background operation" do
      assert {:ok, %Pipeline{operations: [%Operations.Background{color: "#ff0000"}]}} =
               Options.parse("bg=ff0000")

      assert {:ok, %Pipeline{operations: [%Operations.Background{color: "#fff"}]}} =
               Options.parse("bg=%23fff")
    end

    test "bg reads imgix colours: alpha first in ARGB hex, and keywords" do
      for {value, color} <- [
            {"F00", "#F00"},
            {"8F00", "#FF000088"},
            {"FF0000", "#FF0000"},
            {"80FF0000", "#FF000080"},
            {"red", "red"}
          ] do
        assert {:ok, %Pipeline{operations: [%Operations.Background{color: ^color}]}} =
                 Options.parse("bg=" <> value)
      end
    end

    test "a translucent bg loses its opacity in a JPEG, and so does the padding" do
      for options <- ["bg=80FF0000&w=9&h=9&fit=fill", "bg=0F00&fill-color=8F00&w=9&h=9&fit=fill"] do
        assert {:ok, %Pipeline{operations: operations}} = Options.parse(options)

        assert %Operations.Background{jpeg: :drop_opacity} =
                 Enum.find(operations, &is_struct(&1, Operations.Background))

        assert %Operations.Resize{opaque_jpeg_padding?: true} =
                 Enum.find(operations, &is_struct(&1, Operations.Resize))
      end
    end

    # Measured on assets.imgix.net/logo.png, a transparent pixel, 2026-12-13.
    test "a padded image is laid over its padding colour, fill-color before bg" do
      transparent = Image.new!(4, 4, color: [0, 0, 0, 0])

      for {options, expected} <- [
            {"w=8&h=4&fit=fill&fill=solid&fill-color=80FF0000&bg=8000FF00", [255, 0, 0, 128]},
            {"w=8&h=4&fit=fill&fill-color=FF0000", [255, 0, 0]},
            {"w=8&h=4&fit=fill&bg=8000FF00", [0, 255, 0, 128]},
            {"w=8&h=4&fit=fill&fill=solid", [0, 0, 0, 0]}
          ] do
        assert {:ok, pipeline} = Options.parse(options)
        assert {:ok, pipeline} = Normaliser.normalise(pipeline)
        assert {:ok, padded} = Interpreter.execute(pipeline, transparent)
        assert {options, Image.get_pixel!(padded, 4, 2)} == {options, expected}
      end
    end

    test "fill=solid and fill-color are accepted; fill=blur and fill=gen are not supported" do
      assert {:ok, _pipeline} =
               Options.parse("w=100&h=100&fit=fill&fill=solid&fill-color=80FF0000")

      assert {:error, %Error{tag: :unsupported_option}} = Options.parse("fill=blur")
      assert {:error, %Error{tag: :unsupported_option}} = Options.parse("fill=gen")
      assert {:error, %Error{tag: :invalid_option}} = Options.parse("fill=wat")
    end
  end

  describe "geometry" do
    test "flip" do
      assert {:ok, %Pipeline{operations: [%Operations.Flip{direction: :horizontal}]}} =
               Options.parse("flip=h")

      assert {:ok, %Pipeline{operations: [%Operations.Flip{direction: :both}]}} =
               Options.parse("flip=hv")
    end

    test "rot rotates counter-clockwise by any angle and zooms to the frame" do
      for {value, angle} <- [{"90", 270}, {"45", 315}, {"-45", 45}, {"45.5", 314.5}] do
        assert {:ok, %Pipeline{operations: [%Operations.Rotate{angle: ^angle, zoom: true}]}} =
                 Options.parse("rot=" <> value)
      end

      assert {:error, %Error{tag: :invalid_option}} = Options.parse("rot=abc")
    end

    test "orient and or take an EXIF orientation or a degree alias" do
      for {query, value} <- [
            {"orient=2", 2},
            {"or=8", 8},
            {"orient=90", 6},
            {"orient=180", 3},
            {"or=270", 8}
          ] do
        assert {:ok, %Pipeline{operations: [%Operations.Orientation{value: ^value}]}} =
                 Options.parse(query)
      end

      for query <- ["orient=0", "orient=9", "or=45", "orient=x"] do
        assert {:error, %Error{tag: :invalid_option}} = Options.parse(query)
      end
    end

    test "trimcolor sets the colour trim=color trims, and is ignored with trim=auto" do
      assert {:ok, %Pipeline{operations: [%Operations.Trim{color: [255, 255, 0]}]}} =
               Options.parse("trim=color&trimcolor=ff0")

      assert {:ok, %Pipeline{operations: [%Operations.Trim{color: nil}]}} =
               Options.parse("trim=auto&trimcolor=ff0")

      assert {:error, %Error{tag: :invalid_option}} = Options.parse("trim=color&trimcolor=zz")
    end

    test "trim=auto" do
      assert {:ok, %Pipeline{operations: [%Operations.Trim{mode: :border}]}} =
               Options.parse("trim=auto")
    end

    test "border=W,#hex" do
      assert {:ok,
              %Pipeline{
                operations: [
                  %Operations.Border{color: "#000000", top: 5, right: 5, bottom: 5, left: 5}
                ]
              }} = Options.parse("border=5,000000")
    end

    test "border takes a name or hex with the alpha first, inside the image" do
      for {value, color} <- [{"red", "red"}, {"8f00", "#ff000088"}, {"80ff0000", "#ff000080"}] do
        assert {:ok,
                %Pipeline{
                  operations: [
                    %Operations.Border{color: ^color, placement: :inside, order: :after_effects}
                  ]
                }} = Options.parse("border=5," <> value)
      end
    end

    test "dpr scales a border" do
      assert {:ok, %Pipeline{operations: operations}} = Options.parse("w=100&dpr=2&border=10,red")

      assert %Operations.Border{top: 20, left: 20} =
               Enum.find(operations, &is_struct(&1, Operations.Border))
    end

    test "border is read as the live CDN reads it" do
      # Measured on the live CDN, 2026-12-13.
      for {value, width, color} <- [
            {"10,FF0000", 10, "#ff0000"},
            {"10xFF0000", 10, "#ff0000"},
            {"10;RED", 10, "red"},
            {"1e2", 1, "#000000"},
            {"10.5xFF0000", 10, "#000000"},
            {"1,e2", 1, "#000000"},
            {"10,FF00GG", 10, "#000000"},
            {"10,e20", 10, "#e20"},
            {"10.5,FF0000", 10.5, "#ff0000"},
            {"1.5,000", 1.5, "#000"},
            {".5,FF0000", {:relative, 0.5}, "#ff0000"},
            {"1.0,FF0000", {:relative, 1.0}, "#ff0000"},
            {"1,FF0000", 1, "#ff0000"}
          ] do
        {:ok, %Pipeline{operations: [border]}} = Options.parse("border=" <> value)
        assert {value, border.top, border.left, border.color} == {value, width, width, color}
      end
    end

    test "border draws nothing for the forms the live CDN draws nothing for" do
      for value <-
            ~w(10 10%2C 10x 0%2CFF0000 0.0%2CFF0000 0.5xFF0000 %2B10%2CFF0000 %2010%2CFF0000) ++
              ~w(10%20%2CFF0000 10%2C%2CFF0000 10%2CFF0000%2Cextra 10%2C%23FF0000 1e2%2CFF0000) do
        assert {^value, {:error, %Error{tag: :invalid_option}}} =
                 {value, Options.parse("border=" <> value)}

        assert {^value, {:ok, %Pipeline{operations: []}}} =
                 {value, Options.parse("border=" <> value, strict?: false)}
      end
    end

    test "a fractional border covers its edge pixel in proportion, blended as light" do
      black = Image.new!(20, 20, color: [0, 0, 0])

      for {query, pixels} <- [
            # A corner takes the larger share, as live does.
            {"border=2.5,FF0000",
             [{1, 10, [255, 0, 0]}, {2, 10, [188, 0, 0]}, {2, 2, [188, 0, 0]}]},
            {"border=0.1,FF0000", [{1, 10, [255, 0, 0]}, {2, 10, [0, 0, 0]}]},
            {"border=0.125,FF0000", [{2, 10, [188, 0, 0]}, {3, 10, [0, 0, 0]}]}
          ] do
        {:ok, pipeline} = Options.parse(query)
        {:ok, pipeline} = Normaliser.normalise(pipeline)
        {:ok, bordered} = Interpreter.execute(pipeline, black)

        # Half of red in linear light is 187.5 encoded.
        for {x, y, pixel} <- pixels,
            {got, want} <- Enum.zip(Image.get_pixel!(bordered, x, y), pixel) do
          assert {query, x, y, abs(got - want) <= 1} == {query, x, y, true}
        end
      end
    end

    # Measured on kingfisher.jpg, in Adobe RGB, 2026-12-13: live writes the
    # colour in the photo's profile less what is below zero in Display P3.
    test "border on a photo with a wide profile is drawn in the gamut of Display P3" do
      {:ok, adobe} = Image.to_colorspace(Image.new!(20, 20, color: [10, 20, 30]), :adobe_rgb, [])

      for {color, pixel} <- [
            {"00FF00", [101, 254, 0]},
            {"00FFFF", [101, 254, 255]},
            {"3366CC", [51, 102, 204]},
            {"FF0000", [255, 0, 1]}
          ] do
        {:ok, pipeline} = Options.parse("border=2," <> color)
        {:ok, pipeline} = Normaliser.normalise(pipeline)
        {:ok, bordered} = Interpreter.execute(pipeline, adobe)

        for {got, want} <- Enum.zip(Image.get_pixel!(bordered, 0, 10), pixel) do
          assert {color, abs(got - want) <= 1} == {color, true}
        end

        assert Image.ICCProfile.embedded(bordered) == Image.ICCProfile.embedded(adobe)
      end
    end

    test "a fractional border on a transparent image covers its edge in proportion" do
      clear = Image.new!(20, 20, color: [0, 0, 0, 0])
      {:ok, pipeline} = Options.parse("border=2.5,FF0000")
      {:ok, pipeline} = Normaliser.normalise(pipeline)
      {:ok, bordered} = Interpreter.execute(pipeline, clear)

      assert Image.has_alpha?(bordered)
      assert [255, 0, 0, 255] = Image.get_pixel!(bordered, 1, 10)
      assert [_red, 0, 0, alpha] = Image.get_pixel!(bordered, 2, 10)
      assert alpha in 100..160
      assert [_, _, _, 0] = Image.get_pixel!(bordered, 10, 10)
    end

    test "a colour that is not one is an invalid option" do
      for options <- ["border=5,%23nope", "bg=12345", "w=10&h=10&fit=fill&fill-color=nope"] do
        assert {:error, %Error{tag: :invalid_option}} = Options.parse(options)
      end
    end
  end

  describe "overlays" do
    test "mark=<url> emits a Draw operation with one Layer" do
      assert {:ok, %Pipeline{operations: [%Operations.Draw{layers: [layer]}]}} =
               Options.parse("mark=https%3A%2F%2Fexample.com%2Fwm.png")

      assert layer.source.kind == :url
      assert layer.source.ref == "https://example.com/wm.png"
    end
  end

  describe "colorspace" do
    test "cs=srgb emits a Colorspace operation" do
      assert {:ok, %Pipeline{operations: [%Operations.Colorspace{target: :srgb}]}} =
               Options.parse("cs=srgb")
    end

    # Measured on the live CDN, 2026-12-13: each gives the same sRGB pixels.
    test "cs=tinysrgb, cs=cmyk and an upper-case value convert to sRGB as live" do
      for cs <- ["tinysrgb", "cmyk", "SRGB", "TinySRGB"] do
        assert {:ok, %Pipeline{operations: [%Operations.Colorspace{target: :srgb}]}} =
                 Options.parse("cs=" <> cs)
      end
    end

    test "an unknown cs is ignored, as live" do
      for cs <- ["bogus", "origin", ""] do
        assert {:ok, %Pipeline{operations: []}} = Options.parse("cs=" <> cs)
      end
    end

    test "cs=strip is treated as a sRGB conversion (drops embedded ICC profiles)" do
      assert {:ok, %Pipeline{operations: [%Operations.Colorspace{target: :srgb}]}} =
               Options.parse("cs=strip")
    end

    test "monochrome=<color> emits a Tint operation with its alpha as the strength" do
      for {value, color, strength} <- [
            {"ff0000", [255, 0, 0], 1.0},
            {"f00", [255, 0, 0], 1.0},
            {"red", [255, 0, 0], 1.0},
            {"8f00", [255, 0, 0], 0x88 / 255},
            {"80336699", [51, 102, 153], 0x80 / 255}
          ] do
        assert {:ok, %Pipeline{operations: [%Operations.Tint{} = tint]}} =
                 Options.parse("monochrome=" <> value)

        assert tint.method == :display_p3
        assert tint.color == color
        assert_in_delta tint.strength, strength, 0.0001
      end
    end

    test "monochrome with no alpha is dropped as a no-operation" do
      assert {:ok, pipeline} = Options.parse("monochrome=00ff0000")
      assert {:ok, %Pipeline{operations: []}} = Normaliser.normalise(pipeline)
    end

    test "monochrome=<bad hex> returns :invalid_option" do
      assert {:error, %Error{tag: :invalid_option}} = Options.parse("monochrome=zzz")
    end

    test "sepia=<percent> emits a Sepia operation, to a decimal and past 100" do
      for {value, strength} <- [{"80", 0.8}, {"50.5", 0.505}, {"150", 1.5}, {" 50", 0.5}] do
        assert {:ok, %Pipeline{operations: [%Operations.Sepia{method: :display_p3} = sepia]}} =
                 Options.parse("sepia=" <> value)

        assert_in_delta sepia.strength, strength, 0.0001
      end
    end

    test "sepia of 0 or below is dropped as a no-operation" do
      for value <- ["0", "-50"] do
        assert {:ok, pipeline} = Options.parse("sepia=" <> value)
        assert {:ok, %Pipeline{operations: []}} = Normaliser.normalise(pipeline)
      end
    end

    test "monochrome, sepia and the adjustments become one operation" do
      assert {:ok, pipeline} = Options.parse("sepia=100&con=30&monochrome=336699")

      assert {:ok, %Pipeline{operations: [%Operations.Adjust{} = adjust]}} =
               Normaliser.normalise(pipeline)

      assert %Operations.Tint{color: [51, 102, 153]} = adjust.tint
      assert %Operations.Sepia{strength: 1.0} = adjust.sepia
    end

    test "or=<n> emits an Orientation operation" do
      assert {:ok, %Pipeline{operations: [%Operations.Orientation{value: 6}]}} =
               Options.parse("or=6")
    end

    test "or out-of-range returns :invalid_option" do
      assert {:error, %Error{tag: :invalid_option}} = Options.parse("or=9")
    end
  end

  # Measured on the live CDN, 2026-12-13: each list gives the same image.
  describe "numbers" do
    @same_numbers [
      ~w(w=100 w=1e2 w=1E2 w=%2B100 w=100. w=0x64 w=0X64 w=%09100 w=%20100 w=100%20 w=0100 w=1.e2),
      ~w(w=0.5 w=.5 w=5e-1),
      ~w(h=75 h=7.5e1 h=0x4b h=%2B75 h=%2075),
      ~w(q=80 q=0x50 q=8e1 q=%2B80),
      ~w(rot=90 rot=0x5a rot=9e1 rot=%2B90),
      ~w(blur=100 blur=0x64 blur=%2B100 blur=1e2),
      ~w(sat=50 sat=0x32 sat=%2B50 sat=5e1),
      ~w(sat=-50 sat=-0x32),
      ~w(px=10 px=0xa px=1e1 px=%2B10),
      ~w(sharp=50 sharp=5e1),
      ~w(con=30 con=3e1),
      ~w(sepia=50 sepia=5e1 sepia=0x32 sepia=%2B50),
      ~w(bri=20 bri=2e1 bri=0x14 bri=%2B20),
      ~w(gam=40 gam=4e1 gam=0x28),
      ~w(fp-x=0.3&fp-y=0.2 fp-x=3e-1&fp-y=.2 fp-x=%2B0.3&fp-y=2e-1)
    ]

    # Each of these is not read live, or is read as something this parser
    # does not know.
    @unread_numbers ~w(w=100abc w=1e400 w=Infinity w=NaN w=100%2C200 w=1_00 w=-1e2 w=1e2e1) ++
                      ~w(w=100e w=1e2.5 w=0b1100100 w=0o144 w=-0x64 w=00x64 dpr=2e0 dpr=0x2) ++
                      ~w(sat=-5e1 sharp=%2B50 sharp=0x32 con=%2B30 con=0x1e border=1e1%2C000) ++
                      ~w(border=0xa%2C000)

    test "are read as the live CDN reads them" do
      for [first | others] <- @same_numbers, other <- others do
        {:ok, expected} = Options.parse("fit=crop&crop=focalpoint&" <> first)

        assert {other, Options.parse("fit=crop&crop=focalpoint&" <> other)} ==
                 {other, {:ok, expected}}
      end
    end

    test "that the live CDN does not read are refused" do
      for query <- @unread_numbers do
        assert {^query, {:error, %Error{tag: :invalid_option}}} = {query, Options.parse(query)}
      end
    end
  end

  describe "unsupported / unknown" do
    test "cs=adobergb1998 and cs=rgb convert to Adobe RGB and Apple Generic RGB" do
      for {cs, target} <- [
            {"adobergb1998", :adobe_rgb},
            {"AdobeRGB1998", :adobe_rgb},
            {"rgb", :apple_rgb}
          ] do
        assert {:ok, %Pipeline{operations: [%Operations.Colorspace{target: ^target}]}} =
                 Options.parse("cs=" <> cs)
      end
    end

    # Every parameter and alias of https://github.com/imgix/imgix-url-params
    # 11.36.0 that is not implemented.
    @unimplemented ~w(
      annotation ar b ba background-removal-semi-transparency background-remove
      background-replace background-replace-negative-prompt balph bc bf bg-remove
      bg-remove-fallback bg-remove-fg-type bg-remove-semi-transparency
      bg-remove-transparency-threshold bg-replace bg-replace-fallback
      bg-replace-neg-prompt bh blend blend-align blend-alpha blend-clr blend-color
      blend-crop blend-fit blend-h blend-mode blend-pad blend-size blend-w blend-x
      blend-y blendalign blendalpha blendclr blendcolor blendcrop blendfit blendh
      blendmode blendpad blendsize blendw blendx blendy bm border-bottom border-left
      border-radius border-radius-inner border-right border-stroke-color
      border-stroke-size border-top bp bs bw bx by chromasub colorquant colors
      corner-radius dl dpi duotone duotone-alpha exp face-blur face-pixel
      face-pixelate faceindex facepad faces fill-gen-fallback fill-gen-neg-prompt
      fill-gen-pos fill-gen-prompt fill-gen-seed fill-generative-fallback
      fill-generative-negative-prompt fill-generative-position fill-generative-prompt
      fill-generative-seed fill-gradient-cs fill-gradient-linear
      fill-gradient-linear-direction fill-gradient-radial fill-gradient-radial-radius
      fill-gradient-radial-x fill-gradient-radial-y fill-gradient-type fp-debug fp-z
      fps grid-colors grid-size high htn hue interval inv invert iptc
      jpeg-progressive jpg-progressive license-plate-blur loop lossless lp-blur mask
      mask-bg maskbg max-h max-height max-w max-width min-h min-height min-w min-width
      nr nrs object-removal-negative-prompt object-removal-prompt object-removal-rect
      object-removal-seed pad pad-bottom pad-left pad-right pad-top page palette
      pdf-annotation prefix rasterize-bypass rect reverse rot-type rott rottype shad
      skip svg-sanitize t ta tc tcl tf tl tp transparency trim-alpha trim-md trim-pad
      trim-sd trim-tol trimmd trimpad trimsd trimtol tsh tsz tt txt txt-align txt-clip
      txt-clr txt-color txt-fit txt-font txt-lead txt-line txt-line-clr txt-line-color
      txt-pad txt-shad txt-size txt-track txt-width txt-x txt-y txtalign txtclip
      txtclr txtcolor txtfit txtfont txtlead txtline txtlineclr txtlinecolor txtpad
      txtshad txtsize txttrack txtwidth txtx txty upscale upscale-fallback usm usmrad
      vib video-bitrate video-clip-duration video-clip-end video-clip-start
      video-codec video-generate-subtitles video-renditions video-spritesheet-columns
      video-spritesheet-format video-spritesheet-h video-spritesheet-interval
      video-spritesheet-smart-crop video-spritesheet-w video-subtitle-translations
      video-thumbnail video-wave video-wave-align video-wave-amplitude
      video-wave-bg-color video-wave-color video-wave-h video-wave-mode video-wave-pad
      video-wave-scale video-wave-split video-wave-thickness video-wave-w video-wave-x
      video-wave-y
    )

    test "a parameter imgix defines that is not implemented is refused unless strict? is false" do
      for name <- @unimplemented ++ ["mark[4]", "mark-foo", "txt-later"] do
        query = URI.encode_query([{name, "1"}])

        assert {:error, %Error{tag: :unsupported_option, details: %{key: ^name}}} =
                 Options.parse(query)

        assert {:ok, %Pipeline{operations: []}} = Options.parse(query, strict?: false)
      end
    end

    # Measured on the live CDN for each of these, 2026-12-13: imgix serves the
    # image as if the parameter were not there.
    test "a value that cannot be read is refused unless strict? is false" do
      for {name, value} <- [
            {"monochrome", "xyz"},
            {"monochrome", "abc,20"},
            {"crop", "xyz"},
            {"crop", "top,xyz"},
            {"w", "xyz"},
            {"h", "-99999"},
            {"blur", ""},
            {"fit", "abc,20"},
            {"flip", "99999"},
            {"q", "5,abc"},
            {"dpr", "xyz"},
            {"rot", "xyz"},
            {"sat", "xyz"},
            {"trim", "xyz"},
            {"fp-x", "xyz"},
            {"px", "xyz"},
            {"auto", "xyz"}
          ] do
        query = URI.encode_query([{"con", "10"}, {name, value}])
        {:ok, expected} = Options.parse("con=10")

        assert {:error, %Error{tag: :invalid_option}} = Options.parse(query)

        assert {name, value, Options.parse(query, strict?: false)} ==
                 {name, value, {:ok, expected}}
      end
    end

    test "a parameter with a value that cannot be read leaves the others alone" do
      {:ok, expected} = Options.parse("w=100&sepia=50")
      assert Options.parse("w=100&monochrome=xyz&sepia=50", strict?: false) == {:ok, expected}
    end

    # imgix serves the same image with any of these.
    test "a parameter that is not imgix's is ignored" do
      for query <-
            ["vsn=d", "v=3", "utm_source=x", "fbclid=1", "W=50", "foo[]=1", "[=1"] ++
              ["=1", "", "&", "vsn", "_=123", "markup=1", "textile=1"],
          strict? <- [true, false] do
        {:ok, expected} = Options.parse("w=100")
        assert Options.parse("w=100&" <> query, strict?: strict?) == {:ok, expected}
      end
    end

    test "the other names of a parameter are read" do
      for {other, usual} <- [
            {"width=100&height=50&f=crop", "w=100&h=50&fit=crop"},
            {"w=9&h=9&fit=fill&fillcolor=f00", "w=9&h=9&fit=fill&fill-color=f00"},
            {"mono=ff0000", "monochrome=ff0000"},
            {"trim=color&trim-color=f00", "trim=color&trimcolor=f00"},
            {"m=https://a.co/a.png&mw=20&mh=10&mf=crop&ma=top,left&mp=3&malph=30",
             "mark=https://a.co/a.png&mark-w=20&mark-h=10&mark-fit=crop&mark-align=top,left&mark-pad=3&mark-alpha=30"},
            {"m=a.png&mb=https://example.com&ms=20&mx=3&my=4",
             "mark=a.png&mark-base=https://example.com&mark-scale=20&mark-x=3&mark-y=4"},
            {"m=https://a.co/a.png&mtile=grid", "mark=https://a.co/a.png&mark-tile=grid"},
            {"mark[1]=https://a.co/a.png&mw[1]=20", "mark[1]=https://a.co/a.png&mark-w[1]=20"},
            {"width=50&w=100", "w=100"}
          ] do
        assert {:ok, pipeline} = Options.parse(usual)
        assert Options.parse(other) == {:ok, pipeline}
      end
    end

    test "ixlib / ixid client identification keys are silently ignored" do
      assert {:ok, %Pipeline{operations: []}} = Options.parse("ixlib=elixir-1.0&ixid=abc")
    end
  end

  describe "round-trip-friendly canonical ordering" do
    test "rotate -> trim -> flip -> resize -> background -> border -> adjust -> sharpen -> blur -> draw" do
      {:ok, pipeline} =
        Options.parse(
          "blur=200&sharp=20&bri=10&border=2,fff&bg=000&w=200&fit=crop&flip=h&trim=auto&rot=90"
        )

      kinds = Enum.map(pipeline.operations, & &1.__struct__)

      assert kinds == [
               Operations.Rotate,
               Operations.Trim,
               Operations.Flip,
               Operations.Resize,
               Operations.Background,
               Operations.Border,
               Operations.Adjust,
               Operations.Sharpen,
               Operations.Blur
             ]
    end
  end

  describe "frame" do
    test "frame=1 serves the first frame" do
      assert {:ok, %Pipeline{output: %Operations.Format{frame: 1}}} = Options.parse("frame=1")
    end

    test "any other value is ignored" do
      for options <- ["frame=2", "frame=0", "frame=", "frame=first"] do
        assert {:ok, %Pipeline{output: %Operations.Format{frame: nil}}} = Options.parse(options),
               options
      end
    end
  end
end
