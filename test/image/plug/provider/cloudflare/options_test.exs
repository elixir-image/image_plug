defmodule Image.Plug.Provider.Cloudflare.OptionsTest do
  use ExUnit.Case, async: true
  doctest Image.Plug.Provider.Cloudflare.Options

  alias Image.Plug.{Error, Pipeline}
  alias Image.Plug.Pipeline.Interpreter
  alias Image.Plug.Pipeline.Operations
  alias Image.Plug.Provider.Cloudflare.Options

  describe "core resize keys" do
    test "width as integer" do
      assert {:ok, %Pipeline{operations: [%Operations.Resize{width: 200, height: nil}]}} =
               Options.parse("width=200")
    end

    test "a decimal side loses its fraction" do
      assert {:ok, %Pipeline{operations: [%Operations.Resize{width: 100, height: 50}]}} =
               Options.parse("width=100.9,height=50.5")

      assert {:error, %Error{tag: :invalid_option}} = Options.parse("width=0.5")
    end

    test "width=auto" do
      assert {:ok, %Pipeline{operations: [%Operations.Resize{width: :auto}]}} =
               Options.parse("width=auto")
    end

    test "height as integer" do
      assert {:ok, %Pipeline{operations: [%Operations.Resize{width: nil, height: 300}]}} =
               Options.parse("height=300")
    end

    test "width and height combine into one Resize operation" do
      assert {:ok, %Pipeline{operations: [%Operations.Resize{width: 200, height: 300}]}} =
               Options.parse("width=200,height=300")
    end

    test "fit accepts every documented value" do
      for {input, expected} <- [
            {"aspect-crop", :aspect_crop},
            {"contain", :contain},
            {"cover", :cover},
            {"crop", :crop},
            {"pad", :pad},
            {"scale-down", :scale_down},
            {"scale-up", :scale_up},
            {"squeeze", :squeeze}
          ] do
        assert {:ok, %Pipeline{operations: [%Operations.Resize{fit: ^expected}]}} =
                 Options.parse("width=200,fit=#{input}")
      end
    end

    test "a size with no fit is scale-down, Cloudflare's default" do
      assert {:ok, %Pipeline{operations: [%Operations.Resize{fit: :scale_down}]}} =
               Options.parse("width=1000,height=1000")
    end

    test "fit with an invalid value errors :invalid_option" do
      assert {:error, %Error{tag: :invalid_option, details: %{key: "fit"}}} =
               Options.parse("width=200,fit=bogus")
    end

    test "rejects width=0" do
      assert {:error, %Error{tag: :invalid_option}} = Options.parse("width=0")
    end

    test "rejects width=-5" do
      assert {:error, %Error{tag: :invalid_option}} = Options.parse("width=-5")
    end

    test "rejects width=foo" do
      assert {:error, %Error{tag: :invalid_option}} = Options.parse("width=foo")
    end
  end

  describe "format" do
    test "every documented format is accepted" do
      for {input, expected} <- [
            {"auto", :auto},
            {"avif", :avif},
            {"webp", :webp},
            {"jpeg", :jpeg},
            {"baseline-jpeg", :baseline_jpeg},
            {"png", :png},
            {"json", :json}
          ] do
        assert {:ok, %Pipeline{output: %Operations.Format{type: ^expected}}} =
                 Options.parse("format=#{input}")
      end
    end

    test "a JPEG is progressive from 150 × 150 pixels" do
      for options <- ["format=jpeg", "width=200", "format=baseline-jpeg"] do
        assert {:ok, %Pipeline{output: %Operations.Format{progressive: {:above_pixels, 22_499}}}} =
                 Options.parse(options)
      end
    end

    # The live CDN answers `format=jxl` with a 400 (measured 2026-12-15).
    test "unknown format errors :invalid_option" do
      for format <- ["bmp", "jxl"] do
        assert {:error, %Error{tag: :invalid_option, details: %{key: "format"}}} =
                 Options.parse("format=#{format}")
      end
    end
  end

  describe "quality" do
    test "integer in range" do
      assert {:ok, %Pipeline{output: %Operations.Format{quality: 70}}} =
               Options.parse("quality=70")
    end

    test "named values" do
      for {input, expected} <- [
            {"high", 90},
            {"medium-high", 80},
            {"medium-low", 65},
            {"low", 50}
          ] do
        assert {:ok, %Pipeline{output: %Operations.Format{quality: ^expected}}} =
                 Options.parse("quality=#{input}")
      end
    end

    test "out-of-range errors :invalid_option" do
      assert {:error, %Error{tag: :invalid_option}} = Options.parse("quality=0")
      assert {:error, %Error{tag: :invalid_option}} = Options.parse("quality=101")
    end
  end

  describe "aliases" do
    test "single-letter aliases normalise to the canonical key" do
      assert {:ok,
              %Pipeline{
                operations: [%Operations.Resize{width: 100, height: 200, fit: :cover}],
                output: %Operations.Format{type: :webp, quality: 70}
              }} =
               Options.parse("w=100,h=200,fit=cover,q=70,f=webp")
    end
  end

  describe "unknown keys" do
    test "strict? defaults to true" do
      assert {:error, %Error{tag: :unknown_option, details: %{key: "wat"}}} =
               Options.parse("wat=1")
    end

    test "strict?: false ignores unknown keys" do
      assert {:ok, %Pipeline{operations: [%Operations.Resize{width: 200}]}} =
               Options.parse("wat=1,width=200", strict?: false)
    end
  end

  # Measured on developers.cloudflare.com, 2026-12-12.
  describe "repeated options" do
    test "the last applies, under either name, and the others are not checked" do
      for {repeated, last} <- [
            {"width=100,width=200", "width=200"},
            {"w=100,width=200", "width=200"},
            {"width=200,w=100", "width=100"},
            {"width=abc,width=200", "width=200"},
            {"blur=5,blur=20", "blur=20"},
            {"brightness=0.5,brightness=1.5", "brightness=1.5"},
            {"width=200,height=200,fit=cover,fit=pad", "width=200,height=200,fit=pad"}
          ] do
        assert {:ok, pipeline} = Options.parse(repeated)
        assert {:ok, ^pipeline} = Options.parse(last)
      end

      assert {:error, %Error{tag: :invalid_option}} = Options.parse("width=200,width=abc")
    end
  end

  describe "empty input" do
    test "empty string yields an empty pipeline" do
      assert {:ok, %Pipeline{operations: []}} = Options.parse("")
    end
  end

  describe "gravity" do
    test "named values map to canonical atoms" do
      for {input, expected} <- [
            {"auto", :auto},
            {"face", :face},
            {"center", :center},
            {"centre", :center},
            {"left", :west},
            {"right", :east},
            {"top", :north},
            {"bottom", :south},
            {"north", :north},
            {"northeast", :north_east}
          ] do
        assert {:ok, %Pipeline{operations: [%Operations.Resize{gravity: ^expected}]}} =
                 Options.parse("width=100,gravity=#{input}")
      end
    end

    test "XxY normalised coordinates" do
      assert {:ok, %Pipeline{operations: [%Operations.Resize{gravity: {:xy, +0.25, +0.75}}]}} =
               Options.parse("width=100,gravity=0.25x0.75")
    end

    test "out-of-range XxY errors :invalid_option" do
      assert {:error, %Error{tag: :invalid_option}} =
               Options.parse("width=100,gravity=2.0x0.5")
    end
  end

  describe "dpr" do
    test "sets resize.dpr and output.dpr" do
      assert {:ok,
              %Pipeline{
                operations: [%Operations.Resize{dpr: 2}],
                output: %Operations.Format{dpr: 2}
              }} =
               Options.parse("width=100,dpr=2")
    end

    test "may be a decimal, and is kept between 1 and 3" do
      for {value, dpr} <- [
            {"1.5", 1.5},
            {"2.0", 2},
            {"0.5", 1},
            {"0", 1},
            {"3.5", 3},
            {"9", 3},
            {"2.", 2},
            {" 2", 2},
            {".5", 1},
            {"", 1}
          ] do
        assert {:ok,
                %Pipeline{
                  operations: [%Operations.Resize{dpr: ^dpr}],
                  output: %Operations.Format{dpr: ^dpr}
                }} =
                 Options.parse("width=100,dpr=" <> value)
      end

      for value <- ["abc", "1e1", "1.5.5"] do
        assert {:error, %Error{tag: :invalid_option}} = Options.parse("width=100,dpr=" <> value)
      end
    end
  end

  describe "rotate" do
    test "accepts multiples of 90" do
      for angle <- [90, 180, 270, 360] do
        assert {:ok, %Pipeline{operations: [%Operations.Rotate{angle: ^angle}]}} =
                 Options.parse("rotate=#{angle}")
      end
    end

    test "rejects non-multiples of 90" do
      assert {:error, %Error{tag: :invalid_option}} = Options.parse("rotate=45")
    end

    test "flip, then rotate, run before the resize, as Cloudflare documents" do
      assert {:ok, pipeline} = Options.parse("width=300,rotate=90,flip=h")

      assert {:ok,
              %Pipeline{
                operations: [
                  %Operations.Flip{before_resize: true},
                  %Operations.Rotate{before_resize: true},
                  %Operations.Resize{}
                ]
              }} = Image.Plug.Pipeline.Normaliser.normalise(pipeline)
    end
  end

  describe "flip" do
    test "every documented value" do
      for {input, expected} <- [
            {"h", :horizontal},
            {"v", :vertical},
            {"hv", :both}
          ] do
        assert {:ok, %Pipeline{operations: [%Operations.Flip{direction: ^expected}]}} =
                 Options.parse("flip=#{input}")
      end
    end
  end

  describe "trim" do
    test "trim=border" do
      assert {:ok, %Pipeline{operations: [%Operations.Trim{mode: :border}]}} =
               Options.parse("trim=border")
    end

    test "trim=top;right;bottom;left" do
      assert {:ok,
              %Pipeline{
                operations: [
                  %Operations.Trim{mode: :explicit, top: 5, right: 6, bottom: 7, left: 8}
                ]
              }} = Options.parse("trim=5;6;7;8")
    end

    test "trim with too few segments errors" do
      assert {:error, %Error{tag: :invalid_option}} = Options.parse("trim=5;6")
    end

    for value <- ["x;6;7;8", "5;x;7;8", "5;6;x;8", "5;6;7;x", "5;6;7;-1", "5;6;7;8;9"] do
      test "malformed trim #{inspect(value)} reports the whole value" do
        assert {:error,
                %Error{tag: :invalid_option, details: %{key: "trim", value: unquote(value)}}} =
                 Options.parse("trim=" <> unquote(value))
      end
    end

    for value <- ["0.5", "ax0.5", "0.5xa", "-0.1x0.5", "0.5x1.1", "0.5x0.5x0.5", "1e400x0.5"] do
      test "malformed gravity #{inspect(value)} reports the whole value" do
        assert {:error,
                %Error{tag: :invalid_option, details: %{key: "gravity", value: unquote(value)}}} =
                 Options.parse("gravity=" <> unquote(value))
      end
    end
  end

  describe "sizes" do
    # Each is the size of the live CDN's rendering of an 1800x1013 image.
    test "a side that follows from the aspect ratio is rounded down" do
      image = Image.new!(1800, 1013)

      for {options, size} <- [
            {"width=55", {55, 30}},
            {"width=101", {101, 56}},
            {"height=55", {97, 55}},
            {"width=101,dpr=2", {202, 113}},
            {"width=101,height=101", {101, 56}},
            {"width=200,height=80", {142, 80}},
            {"width=101,fit=cover", {101, 56}},
            {"width=101,fit=pad", {101, 56}},
            {"width=101,fit=scale-up", {1800, 1013}},
            {"width=2500,fit=contain", {2500, 1406}},
            {"width=2500", {1800, 1013}},
            {"width=3,height=200", {3, 1}},
            {"width=1", {1, 1}}
          ] do
        assert {:ok, pipeline} = Options.parse(options)
        assert {:ok, resized} = Interpreter.execute(pipeline, image)
        assert {options, size} == {options, {Image.width(resized), Image.height(resized)}}
      end
    end

    test "a cover is cut from the covering box with its covered side rounded down" do
      # 1000x666: 300 wide covers at 199.8 high, rounded down to 199, and the
      # box is cut from its middle, half a pixel rounding up.
      image = Image.open!(Path.expand("../../../../fixtures/images/landscape.jpg", __DIR__))
      assert {:ok, pipeline} = Options.parse("width=300,height=101,fit=cover")
      assert {:ok, resized} = Interpreter.execute(pipeline, image)

      covering = Image.thumbnail!(image, "300x199", fit: :fill)
      expected = Image.crop!(covering, 0, 49, 300, 101)
      assert Image.shape(resized) == Image.shape(expected)
      assert {:ok, +0.0, _difference} = Image.compare(resized, expected)
    end
  end

  describe "border" do
    test "uniform width form" do
      assert {:ok,
              %Pipeline{
                operations: [
                  %Operations.Border{color: "#ff0000", top: 4, right: 4, bottom: 4, left: 4}
                ]
              }} = Options.parse("border=color=#ff0000;width=4")
    end

    test "per-side form" do
      assert {:ok,
              %Pipeline{
                operations: [
                  %Operations.Border{color: "#000000", top: 1, right: 2, bottom: 3, left: 4}
                ]
              }} = Options.parse("border=top=1;right=2;bottom=3;left=4")
    end

    test "a colour that is not one is an invalid option" do
      for options <- [
            "border=color=notacolour;width=4",
            "background=notacolour",
            "background=#12"
          ] do
        assert {:error, %Error{tag: :invalid_option}} = Options.parse(options)
      end
    end

    test "a border that is not color, width or sides, each given once as key=value, is an invalid option" do
      for options <- [
            "border=bogus",
            "border=color:red;width:5",
            "border=color=red;width:5",
            "border=color=red;width=5;bogus=1",
            "border={color:red;width:20}",
            "border=w=5",
            "border=color=red",
            "border=width=5;top=2",
            "border=width=5;width=6",
            "border=top=1;top=2",
            "border=width=",
            "border"
          ] do
        result = Options.parse(options)
        assert {^options, {:error, %Error{tag: :invalid_option}}} = {options, result}
      end
    end

    test "an empty border is ignored, as on the live CDN" do
      assert {:ok, %Pipeline{operations: []}} = Options.parse("border=")
    end

    test "spaces and empty fields around a border's fields are allowed" do
      assert {:ok,
              %Pipeline{
                operations: [
                  %Operations.Border{color: "red", top: 5, right: 5, bottom: 5, left: 5}
                ]
              }} = Options.parse("border= color = red ;; width = 5 ")
    end
  end

  # Accepted on developers.cloudflare.com, 2026-12-12.
  describe "colours with commas" do
    @colors [
      "rgb(255,0,0)",
      "rgb(255, 0, 0)",
      "rgb(100%,0%,0%)",
      "RGB(255,0,0)",
      "rgb(300,0,0)",
      "rgba(255,0,0,0.5)",
      "rgba(255,0,0,50%)",
      "hsl(0,100%,50%)",
      "hsla(0,100%,50%,0.5)"
    ]

    test "background takes them, wherever it stands" do
      for color <- @colors,
          options <- [
            "background=#{color}",
            "width=200,background=#{color}",
            "background=#{color},width=200",
            "width=200,background=#{color},height=100"
          ] do
        assert {^options, {:ok, %Pipeline{operations: operations}}} =
                 {options, Options.parse(options)}

        assert %Operations.Background{color: ^color} =
                 Enum.find(operations, &is_struct(&1, Operations.Background))
      end
    end

    test "border and draw take them" do
      for color <- @colors do
        assert {:ok,
                %Pipeline{
                  operations: [%Operations.Border{color: ^color, top: 2}, %Operations.Sharpen{}]
                }} =
                 Options.parse("border=color=#{color};width=2,sharpen=1")

        assert {:ok, %Pipeline{operations: [%Operations.Draw{layers: [layer]}]}} =
                 Options.parse(
                   "draw=url(https://example.com/a,b.png);background=#{color};width=9"
                 )

        assert %Operations.Draw.Layer{background: ^color, width: 9} = layer
        assert layer.source.ref == "https://example.com/a,b.png"
      end
    end

    test "a parenthesis that is not closed, or a colour that is not one, is refused" do
      for options <- [
            "background=rgb(255,0,0",
            "background=rgb(255,0,0,width=200",
            "background=rgb(255,0)",
            "background=rgb()",
            "background=(((((",
            "border=color=rgb(1,2);width=2",
            "draw=url(https://example.com/a.png);background=bogus",
            "draw=url(https://example.com/a.png);background="
          ] do
        assert {^options, {:error, %Error{tag: :invalid_option}}} =
                 {options, Options.parse(options)}
      end
    end
  end

  describe "effects" do
    test "background appends a Background operation" do
      assert {:ok, %Pipeline{operations: [%Operations.Background{color: "#fff"}]}} =
               Options.parse("background=#fff")
    end

    test "a translucent background is opaque in a JPEG, and so is the padding" do
      assert {:ok, %Pipeline{operations: operations}} =
               Options.parse("width=9,height=9,fit=pad,background=rgba(255,0,0,0.5)")

      assert %Operations.Background{jpeg: :opaque} =
               Enum.find(operations, &is_struct(&1, Operations.Background))

      assert %Operations.Resize{opaque_jpeg_padding?: true} =
               Enum.find(operations, &is_struct(&1, Operations.Resize))
    end

    # Measured on developers.cloudflare.com, 2026-12-13.
    test "a pad to a box puts the image on white unless background says otherwise" do
      image = Image.open!(Path.expand("../../../../fixtures/images/alpha.png", __DIR__))

      for {options, alpha?} <- [
            {"width=80,height=40,fit=pad", false},
            {"width=40,height=41,fit=pad", false},
            {"width=80,height=40,fit=pad,background=red", false},
            {"width=80,height=40,fit=pad,background=transparent", true},
            {"width=40,fit=pad", true},
            {"width=80,height=40,fit=contain", true}
          ] do
        assert {:ok, pipeline} = Options.parse(options)
        assert {:ok, result} = Interpreter.execute(pipeline, image)
        assert {options, Image.has_alpha?(result)} == {options, alpha?}
      end

      # The corners of alpha.png are transparent black: they come out white.
      assert {:ok, pipeline} = Options.parse("width=80,height=40,fit=pad")
      assert {:ok, padded} = Interpreter.execute(pipeline, image)
      assert Image.get_pixel!(padded, 21, 1) == [255, 255, 255]
    end

    # Measured on developers.cloudflare.com, 2026-12-12: N is rounded to
    # a whole radius of a triangular kernel, and N / 2 is far too weak
    # for a small N.
    test "blur N maps to the sigma with the spread of Cloudflare's kernel" do
      for {value, radius} <- [
            {0.1, 0},
            {0.5, 1},
            {1, 1},
            {1.4, 1},
            {1.5, 2},
            {20, 20},
            {250, 250},
            {300, 250}
          ] do
        expected = :math.sqrt(radius * (radius + 2)) / 2

        assert {:ok, %Pipeline{operations: [%Operations.Blur{sigma: sigma}]}} =
                 Options.parse("blur=#{value}")

        assert_in_delta sigma, expected, 1.0e-9
      end
    end

    test "sharpen N adds N times the difference from a 3x3 average, up to 10" do
      for {value, amount} <- [{"2", 2.0}, {"0.5", 0.5}, {"10", 10.0}, {"50", 10.0}] do
        assert {:ok, %Pipeline{operations: [operation]}} = Options.parse("sharpen=#{value}")

        assert operation == %Operations.Sharpen{
                 method: :unsharp_mask,
                 average: :box,
                 amount: amount
               }
      end
    end

    test "brightness/contrast/gamma/saturation fold into one Adjust operation" do
      assert {:ok,
              %Pipeline{
                operations: [
                  %Operations.Adjust{
                    method: :encoded,
                    brightness: +1.2,
                    contrast: +0.9,
                    gamma: +1.1,
                    saturation: +0.5
                  }
                ]
              }} =
               Options.parse("brightness=1.2,contrast=0.9,gamma=1.1,saturation=0.5")
    end

    # Measured on developers.cloudflare.com, 2026-12-12.
    test "a brightness, contrast or gamma of 0 changes nothing" do
      for option <- ["brightness", "contrast", "gamma"], value <- ["0", "0.0", "", "NaN", "1"] do
        assert {:ok, %Pipeline{operations: [operation]}} = Options.parse("#{option}=#{value}")
        assert operation == %Operations.Adjust{method: :encoded}
      end
    end

    test "a saturation of 0 is the grey image" do
      assert {:ok, %Pipeline{operations: [%Operations.Adjust{saturation: saturation}]}} =
               Options.parse("saturation=0")

      assert saturation == 0.0

      for value <- ["", "NaN", "1"] do
        assert {:ok, %Pipeline{operations: [operation]}} = Options.parse("saturation=" <> value)
        assert operation == %Operations.Adjust{method: :encoded}
      end
    end

    test "brightness, contrast, gamma and saturation go up to 255" do
      for option <- ["brightness", "contrast", "gamma", "saturation"] do
        assert {:ok, %Pipeline{operations: [%Operations.Adjust{}]}} =
                 Options.parse("#{option}=255")

        for value <- ["255.1", "1000", "1e300", "Infinity"] do
          assert {:error, %Error{tag: :invalid_option}} = Options.parse("#{option}=#{value}")
        end
      end
    end

    test "an effect takes a number with spaces around it, or with a bare decimal point" do
      for {value, number} <- [
            {".5", 0.5},
            {"+.5", 0.5},
            {"2.", 2.0},
            {" 1.5", 1.5},
            {"1.5 ", 1.5}
          ] do
        assert {:ok, %Pipeline{operations: [%Operations.Adjust{brightness: ^number}]}} =
                 Options.parse("brightness=" <> value)

        assert {:ok, %Pipeline{operations: [%Operations.Sharpen{amount: ^number}]}} =
                 Options.parse("sharpen=" <> value)
      end

      for option <- ["blur", "sharpen"], value <- ["", "NaN"] do
        assert Options.parse("#{option}=#{value}") == Options.parse("#{option}=0")
      end
    end
  end

  describe "metadata / anim / compression" do
    test "metadata sets output.metadata" do
      for {input, expected} <- [
            {"copyright", :copyright},
            {"keep", :keep},
            {"none", :none}
          ] do
        assert {:ok, %Pipeline{output: %Operations.Format{metadata: ^expected}}} =
                 Options.parse("metadata=#{input}")
      end
    end

    test "anim=false sets output.anim?" do
      assert {:ok, %Pipeline{output: %Operations.Format{anim?: false}}} =
               Options.parse("anim=false")
    end

    test "compression=fast sets output.compression" do
      assert {:ok, %Pipeline{output: %Operations.Format{compression: :fast}}} =
               Options.parse("compression=fast")
    end
  end

  describe "onerror" do
    test "redirect maps to :fallback_to_source" do
      assert {:ok, %Pipeline{on_error: :fallback_to_source}} = Options.parse("onerror=redirect")
    end
  end

  describe "draw= sub-grammar" do
    test "single layer with url() only" do
      assert {:ok, %Pipeline{operations: [%Operations.Draw{layers: [layer]}]}} =
               Options.parse("draw=url(https://example.com/wm.png)")

      assert layer.source.kind == :url
      assert layer.source.ref == "https://example.com/wm.png"
      assert layer.opacity == 1.0
      assert layer.position == nil
      assert layer.fit == :scale_down
    end

    test "with size and position fields" do
      assert {:ok,
              %Pipeline{
                operations: [
                  %Operations.Draw{
                    layers: [
                      %Operations.Draw.Layer{
                        width: 100,
                        height: 100,
                        opacity: +0.5,
                        position: {:offset, [top: nil, right: 5, bottom: 5, left: nil]}
                      }
                    ]
                  }
                ]
              }} =
               Options.parse(
                 "draw=url(https://example.com/wm.png);width=100;height=100;opacity=0.5;right=5;bottom=5"
               )
    end

    test "multiple draw= entries become multiple layers in order" do
      {:ok, %Pipeline{operations: [%Operations.Draw{layers: layers}]}} =
        Options.parse(
          "draw=url(https://example.com/a.png);width=50," <>
            "draw=url(https://example.com/b.png);width=75"
        )

      assert length(layers) == 2
      assert Enum.at(layers, 0).source.ref == "https://example.com/a.png"
      assert Enum.at(layers, 1).source.ref == "https://example.com/b.png"
    end

    test "rejects setting both top and bottom" do
      assert {:error, %Error{tag: :invalid_option}} =
               Options.parse("draw=url(https://example.com/wm.png);top=5;bottom=5")
    end

    test "rejects setting both left and right" do
      assert {:error, %Error{tag: :invalid_option}} =
               Options.parse("draw=url(https://example.com/wm.png);left=5;right=5")
    end

    test "rejects opacity outside 0..1" do
      assert {:error, %Error{tag: :invalid_option}} =
               Options.parse("draw=url(https://example.com/wm.png);opacity=2.0")
    end

    test "rejects rotate that is not 0/90/180/270" do
      assert {:error, %Error{tag: :invalid_option}} =
               Options.parse("draw=url(https://example.com/wm.png);rotate=45")
    end

    test "rejects missing url(...)" do
      assert {:error, %Error{tag: :invalid_option}} =
               Options.parse("draw=width=100")
    end
  end

  describe "decimal options" do
    test "a decimal option refuses a negative number and one with text after it" do
      for option <- ["brightness", "contrast", "gamma", "saturation"],
          value <- ["-1", "1x", ".", "0x10", "1.5.5"] do
        assert {:error, %Error{tag: :invalid_option}} = Options.parse("#{option}=#{value}")
      end
    end
  end

  describe "canonical ordering" do
    test "rotate -> trim -> flip -> resize -> background -> border -> adjust -> sharpen -> blur" do
      {:ok, pipeline} =
        Options.parse(
          "blur=10,sharpen=1,brightness=1.1,border=color=#fff;width=2," <>
            "background=#000,width=200,fit=cover,flip=h,trim=border,rotate=90"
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
end
