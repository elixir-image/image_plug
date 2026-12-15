defmodule Image.Plug.Provider.ImageKit.OptionsTest do
  use ExUnit.Case, async: true
  doctest Image.Plug.Provider.ImageKit.Options

  alias Image.Plug.{Error, Pipeline}
  alias Image.Plug.Pipeline.{Interpreter, Normaliser, Operations}
  alias Image.Plug.Provider.ImageKit.Options

  describe "sizing" do
    test "w + h" do
      assert {:ok, %Pipeline{operations: [%Operations.Resize{width: 200, height: 100}]}} =
               Options.parse("w-200,h-100")
    end

    test "c- crop strategies map to canonical fit atoms" do
      mapping = [
        {"maintain_ratio", :cover},
        {"force", :squeeze},
        {"at_least", :outside},
        {"at_max", :scale_down},
        {"at_max_enlarge", :contain}
      ]

      for {wire, atom} <- mapping do
        assert {:ok, %Pipeline{operations: [%Operations.Resize{fit: ^atom}]}} =
                 Options.parse("w-100,c-#{wire}")
      end
    end

    test "cm- crop modes map to canonical fit atoms" do
      mapping = [
        {"extract", :extract},
        {"pad_extract", :pad_extract},
        {"pad_resize", :pad}
      ]

      for {wire, atom} <- mapping do
        assert {:ok, %Pipeline{operations: [%Operations.Resize{fit: ^atom}]}} =
                 Options.parse("w-100,cm-#{wire}")
      end
    end

    test "b- drops the padding" do
      for {mode, fit} <- [{"pad_resize", :contain}, {"pad_extract", :extract}] do
        assert {:ok, %Pipeline{operations: operations}} =
                 Options.parse("w-200,h-100,cm-#{mode},b-5_FF0000")

        assert [%Operations.Resize{fit: ^fit}, %Operations.Border{}] = operations
      end
    end

    test "fo- places the image in the padding of cm-pad_resize, and x-/y- do not" do
      for {focus, x_position, y_position} <- [
            {"", :center, :center},
            {",fo-center", :center, :center},
            {",fo-custom", :center, :center},
            {",fo-auto", :center, :center},
            {",fo-face", :center, :center},
            {",fo-top", :center, :start},
            {",fo-bottom_right", :end, :end},
            {",fo-left,x-10,y-10", :start, :center},
            {",xc-10", :center, :center}
          ] do
        assert {:ok, %Pipeline{operations: [%Operations.Resize{} = resize]}} =
                 Options.parse("w-200,h-100,cm-pad_resize" <> focus)

        assert {focus, resize.x_position, resize.y_position} ==
                 {focus, {x_position, 0}, {y_position, 0}}
      end
    end

    test "one of x-/y- or xc-/yc- counts the other as 0" do
      for mode <- ["c-maintain_ratio", "cm-extract", "cm-pad_extract"],
          {options, gravity} <- [
            {"x-10", {:crop_offset, 10, 0}},
            {"fo-bottom,y-30", {:crop_offset, 0, 30}},
            {"xc-200", {:crop_center, 200, 0}},
            {"yc-120", {:crop_center, 0, 120}}
          ] do
        assert {:ok, %Pipeline{operations: [%Operations.Resize{gravity: ^gravity}]}} =
                 Options.parse("w-300,h-200,#{mode},#{options}")
      end
    end

    test "a crop mode under c- or a crop strategy under cm- is refused, as ImageKit ignores it" do
      for wire <- ["extract", "pad_extract", "pad_resize"] do
        assert {:error, %Error{tag: :invalid_option}} = Options.parse("w-100,c-#{wire}")
      end

      for wire <- ["maintain_ratio", "force", "at_least", "at_max", "at_max_enlarge"] do
        assert {:error, %Error{tag: :invalid_option}} = Options.parse("w-100,cm-#{wire}")
      end
    end

    # Measured on the live CDN, 2026-12-13: x-0.5 is x-1 and x-0.4 is x-0.
    test "an extract rounds decimal x-/y- half up to a pixel" do
      for {options, gravity} <- [
            {"x-0.5,y-0.4", {:crop_offset, 1, 0}},
            {"x-1.5,y-2.5", {:crop_offset, 2, 3}},
            {"x-1.0,y-10.6", {:crop_offset, 1, 11}},
            {"x-0.9,yc-300.5", {:crop_offset, 1, {:center, 300.5}}}
          ] do
        assert {:ok, %Pipeline{operations: [%Operations.Resize{gravity: ^gravity}]}} =
                 Options.parse("w-200,h-200,cm-extract," <> options)

        assert {:ok, %Pipeline{operations: [%Operations.Resize{gravity: ^gravity}]}} =
                 Options.parse("w-200,h-200,cm-pad_extract," <> options)
      end
    end

    # The live CDN fails such a request and serves the original.
    test "a crop that resizes refuses x-/y- with a fraction" do
      for options <- ["y-0.5", "x-0,y-10.5", "x-0.5,y-0", "fo-custom,x-1.5,y-0", "x-0.5,yc-5"] do
        assert {:error, %Error{tag: :invalid_option}} = Options.parse("w-300,h-200," <> options)
      end

      assert {:ok, %Pipeline{operations: [%Operations.Resize{gravity: {:crop_offset, 1, 10}}]}} =
               Options.parse("w-300,h-200,x-1.0,y-10.0")
    end

    test "xc-/yc- may have a fraction" do
      assert {:ok,
              %Pipeline{operations: [%Operations.Resize{gravity: {:crop_center, 150.5, 100}}]}} =
               Options.parse("w-300,h-200,xc-150.5,yc-100")
    end

    test "fo-custom + integer x-/y- are the crop's top-left corner in resized pixels" do
      assert {:ok, %Pipeline{operations: [%Operations.Resize{gravity: {:crop_offset, 300, 0}}]}} =
               Options.parse("w-100,cm-extract,fo-custom,x-300,y-0")
    end

    test "fo-custom + xc-/yc- are the crop's centre in resized pixels" do
      assert {:ok, %Pipeline{operations: [%Operations.Resize{gravity: {:crop_center, 30, 150}}]}} =
               Options.parse("w-60,h-300,fo-custom,xc-30,yc-150")
    end

    test "x-/y- and xc-/yc- place the crop without fo-custom" do
      assert {:ok,
              %Pipeline{
                operations: [%Operations.Resize{fit: :cover, gravity: {:crop_offset, 0, 100}}]
              }} =
               Options.parse("w-300,h-200,x-0,y-100")

      assert {:ok,
              %Pipeline{
                operations: [%Operations.Resize{fit: :extract, gravity: {:crop_center, 300, 400}}]
              }} =
               Options.parse("w-200,h-200,cm-extract,xc-300,yc-400")
    end

    test "x-/y- override a compass focus" do
      assert {:ok, %Pipeline{operations: [%Operations.Resize{gravity: {:crop_offset, 5, 6}}]}} =
               Options.parse("w-300,h-200,fo-left,x-5,y-6")
    end

    test "a compass focus without x-/y- is kept" do
      assert {:ok, %Pipeline{operations: [%Operations.Resize{gravity: :west}]}} =
               Options.parse("w-300,h-200,fo-left")
    end

    test "fo-custom alone centres the crop, having no stored focus area" do
      assert {:ok, %Pipeline{operations: [%Operations.Resize{gravity: :center}]}} =
               Options.parse("w-60,h-300,fo-custom")
    end

    # Measured on the live CDN, 2026-12-13: each axis is placed on its own,
    # and x or y wins over xc or yc on the same axis.
    test "x-/y- and xc-/yc- place each axis on its own" do
      for {options, gravity} <- [
            {"x-10,yc-200", {:crop_offset, 10, {:center, 200}}},
            {"xc-110,y-100", {:crop_offset, {:center, 110}, 100}},
            {"x-10,xc-300,y-100", {:crop_offset, 10, 100}},
            {"xc-300,x-10,y-100,yc-5", {:crop_offset, 10, 100}},
            {"x-10,xc-5,yc-7", {:crop_offset, 10, {:center, 7}}},
            {"y-10,xc-5", {:crop_offset, {:center, 5}, 10}}
          ] do
        assert {:ok, %Pipeline{operations: [%Operations.Resize{gravity: ^gravity}]}} =
                 Options.parse("w-60,h-300,fo-custom," <> options)
      end
    end

    for options <- ["xc--1,yc-5", "xc-.5,yc-5", "xc-abc,yc-5", "xc-5.,yc-5"] do
      test "fo-custom with malformed #{options} errors" do
        assert {:error, %Error{tag: :invalid_option}} =
                 Options.parse("w-60,h-300,fo-custom," <> unquote(options))
      end
    end

    for value <- ["-1", "-1.5", "abc", "1e2", "0.5.5", ".5", "5.", ""] do
      test "malformed focal coordinate #{inspect(value)} errors" do
        assert {:error, %Error{tag: :invalid_option}} =
                 Options.parse("w-100,cm-extract,fo-custom,x-" <> unquote(value) <> ",y-10")
      end
    end

    test "fo-top maps to gravity :north" do
      assert {:ok, %Pipeline{operations: [%Operations.Resize{gravity: :north}]}} =
               Options.parse("w-100,cm-extract,fo-top")
    end

    test "fo-face maps to :face" do
      assert {:ok, %Pipeline{operations: [%Operations.Resize{gravity: :face}]}} =
               Options.parse("w-100,cm-extract,fo-face")
    end

    # Measured on the live CDN, 2026-12-13.
    test "a dpr outside 0.1 to 5 is ignored" do
      for value <- ["5.01", "10", "0.09", "0", "-1", "-0.5"] do
        assert {:ok, %Pipeline{operations: [%Operations.Resize{dpr: 1}]}} =
                 Options.parse("w-100,dpr-" <> value)
      end
    end

    test "dpr-auto is a Sec-CH-DPR or DPR hint from 0.1 to 5, and varies on both" do
      for {hint, dpr} <- [
            {"2", 2},
            {" 1.37 ", 1.37},
            {"0.5", 0.5},
            {"5", 5},
            {"8", 1},
            {"0", 1},
            {"abc", 1},
            {nil, 1}
          ] do
        assert {:ok,
                %Pipeline{
                  operations: [%Operations.Resize{dpr: ^dpr}],
                  vary: ["Sec-CH-DPR", "DPR", "Save-Data"]
                }} = Options.parse("w-100,dpr-auto", client_dpr: hint)
      end

      assert {:ok, %Pipeline{vary: []}} = Options.parse("w-100,dpr-2,q-80", client_dpr: "3")
    end

    # Measured on the live CDN, 2026-12-13.
    test "a PNG is a palette unless lo-true, with fewer colours at a lower quality" do
      for {options, lossy, palette_quality} <- [
            {"w-100", true, 65},
            {"w-100,q-10", true, 3},
            {"w-100,q-50", true, 17},
            {"w-100,q-80", true, 56},
            {"w-100,q-1", true, 1},
            {"w-100,lo-false,q-70", true, 40},
            {"w-100,lo-true", false, 65}
          ] do
        assert {:ok,
                %Pipeline{
                  output: %Operations.Format{lossy: ^lossy, palette_quality: ^palette_quality}
                }} = Options.parse(options)
      end

      assert {:ok, %Pipeline{output: %Operations.Format{palette_quality: 17}}} =
               Options.parse("w-100", save_data: "on")
    end

    # Measured on the live CDN, 2026-12-13.
    test "Save-Data: on makes the quality 50 unless q- gives one, and varies on Save-Data" do
      for {options, save_data, quality, vary} <- [
            {"w-100", "on", 50, ["Save-Data"]},
            {"w-100", " ON ", 50, ["Save-Data"]},
            {"w-100", "1", 85, ["Save-Data"]},
            {"w-100", nil, 85, ["Save-Data"]},
            {"w-100,q-80", "on", 80, []}
          ] do
        assert {:ok, %Pipeline{output: %Operations.Format{quality: ^quality}, vary: ^vary}} =
                 Options.parse(options, save_data: save_data)
      end
    end

    test "dpr may be a decimal" do
      for {value, dpr} <- [
            {"1.5", 1.5},
            {"2.0", 2},
            {"0.75", 0.75},
            {"4.5", 4.5},
            {"5", 5},
            {"0.1", 0.1},
            {".5", 0.5}
          ] do
        assert {:ok, %Pipeline{operations: [%Operations.Resize{dpr: ^dpr}]}} =
                 Options.parse("w-100,dpr-" <> value)
      end

      for value <- ["", "abc", "1e1", "1.5.5", "-"] do
        assert {:error, %Error{tag: :invalid_option}} = Options.parse("w-100,dpr-" <> value)
      end
    end

    test "a side below 1 is relative to the image" do
      for {value, side} <- [
            {"0.5", {:relative, 0.5, :nearest}},
            {"1", 1},
            {"1.0", 1},
            {"100.5", 100.5}
          ] do
        assert {:ok, %Pipeline{operations: [%Operations.Resize{width: ^side}]}} =
                 Options.parse("w-" <> value)

        assert {:ok, %Pipeline{operations: [%Operations.Resize{height: ^side}]}} =
                 Options.parse("h-" <> value)
      end

      for value <- ["", "0", "0.0", "-0.5", "abc", "1e2"] do
        assert {:error, %Error{tag: :invalid_option}} = Options.parse("w-" <> value)
      end
    end
  end

  describe "format" do
    test "f-jpg/png/webp/avif" do
      mapping = [{"jpg", :jpeg}, {"png", :png}, {"webp", :webp}, {"avif", :avif}]

      for {wire, atom} <- mapping do
        assert {:ok, %Pipeline{output: %Operations.Format{type: ^atom}}} =
                 Options.parse("f-#{wire}")
      end
    end

    # Measured on the live CDN, 2026-12-13, and `f-jxl` on 2026-12-15.
    test "f- that ImageKit does not encode, f-gif among them, is ignored" do
      assert {:ok, default} = Options.parse("w-10")

      for f <- ["gif", "jxl", "PNG", "bogus"] do
        assert {:ok, ignored} = Options.parse("w-10,f-" <> f)
        assert {f, ignored.output} == {f, default.output}
      end
    end

    # The live CDN never chooses JPEG XL (measured 2026-12-15).
    test "f-auto sets type :auto, choosing AVIF or WebP" do
      assert {:ok, %Pipeline{output: %Operations.Format{type: :auto, auto_types: [:avif, :webp]}}} =
               Options.parse("f-auto")
    end

    test "q-<int> in 1..100" do
      assert {:ok, %Pipeline{output: %Operations.Format{quality: 85}}} = Options.parse("q-85")
    end

    test "q out of range errors :invalid_option" do
      assert {:error, %Error{tag: :invalid_option}} = Options.parse("q-150")
    end
  end

  describe "effects" do
    # Measured on ImageKit's demo `default-image.jpg`, 2026-12-12: `bl-N`
    # is `Image.blur/2` at sigma N, `bl-0` renders as `bl-1` and anything
    # over 100 as `bl-100`.
    test "bl-<n> maps to Blur sigma n, held to 1..100" do
      for {value, sigma} <- [
            {0, 1.0},
            {1, 1.0},
            {6, 6.0},
            {100, 100.0},
            {101, 100.0},
            {500, 100.0}
          ] do
        assert {:ok, %Pipeline{operations: [%Operations.Blur{sigma: ^sigma}]}} =
                 Options.parse("bl-#{value}")
      end
    end

    test "bl refuses a value that is not a whole number" do
      for option <- ["bl", "bl-", "bl-1.5", "bl--5", "bl-abc"] do
        assert {:error, %Error{tag: :invalid_option}} = Options.parse(option)
      end
    end

    test "e-blur is not an ImageKit effect" do
      assert {:error, %Error{tag: :unknown_option}} = Options.parse("e-blur-300")
    end

    test "e-sharpen-N is a whole sigma of N, up to 10" do
      for {value, sigma} <- [{"0", 0.0}, {"0.5", 0.0}, {"1.5", 1.0}, {"5", 5.0}, {"10", 10.0}] do
        assert {:ok, %Pipeline{operations: [operation]}} = Options.parse("e-sharpen-#{value}")

        assert operation == %Operations.Sharpen{
                 sigma: sigma,
                 flat_amount: 1.0,
                 jagged_amount: 2.0
               }
      end
    end

    test "e-sharpen without a level, or with one over 10, is mild" do
      for value <- ["e-sharpen", "e-sharpen-11", "e-sharpen-100"] do
        assert {:ok, %Pipeline{operations: [operation]}} = Options.parse(value)

        assert operation == %Operations.Sharpen{
                 method: :unsharp_mask,
                 average: :box,
                 amount: 0.375
               }
      end
    end

    test "e-grayscale sets adjust.saturation to 0" do
      assert {:ok,
              %Pipeline{operations: [%Operations.Adjust{method: :encoded, saturation: +0.0}]}} =
               Options.parse("e-grayscale")
    end

    # Measured on ik.imagekit.io, 2026-12-12: red is 54, green 182, blue 18
    # and 8040C0 is 86.
    test "e-grayscale makes the border and the padding of its stage grey" do
      for {color, grey} <- [
            {"FF0000", "#363636FF"},
            {"green", "#5B5B5BFF"},
            {"00FF00", "#B6B6B6FF"},
            {"0000FF", "#121212FF"},
            {"8040C0", "#565656FF"}
          ] do
        assert {:ok,
                %Pipeline{operations: [%Operations.Border{color: ^grey}, %Operations.Adjust{}]}} =
                 Options.parse("b-5_#{color},e-grayscale")

        assert {:ok, %Pipeline{operations: [%Operations.Resize{background: ^grey} | _]}} =
                 Options.parse("w-9,h-9,cm-pad_resize,bg-#{color},e-grayscale")
      end
    end

    test "e-grayscale makes the padding of an opaque image grey, but not a translucent fill" do
      assert {:ok,
              %Pipeline{
                operations: [%Operations.Border{color: "#36363680"}, %Operations.Adjust{}]
              }} =
               Options.parse("b-5_FF000050,e-grayscale")

      for {options, fill} <- [
            {"w-9,h-9,cm-pad_resize,bg-FF000050,e-grayscale", "#36363680"},
            {"rt-20,bg-FF000050,e-grayscale", "#6c6c6c80"},
            {"rt-90,bg-FF000050,e-grayscale", "#36363680"},
            {"w-9,bg-FF000050", "#FF000080"},
            {"w-9,bg-FF000050,r-5", nil}
          ] do
        assert {:ok, %Pipeline{operations: operations}} = Options.parse(options)

        assert %Operations.Background{color: "#FF000080", opaque_fill: ^fill} =
                 List.last(operations)
      end
    end

    test "e-grayscale leaves the colours that it is drawn over to the picture" do
      assert {:ok,
              %Pipeline{
                operations: [%Operations.Background{color: "#FF0000"}, %Operations.Adjust{}]
              }} =
               Options.parse("bg-FF0000,e-grayscale")

      assert {:ok,
              %Pipeline{
                operations: [
                  %Operations.Border{color: "#FF0000"},
                  %Operations.Stage{},
                  %Operations.Adjust{}
                ]
              }} =
               Options.parse("b-5_FF0000:e-grayscale")

      assert {:ok, %Pipeline{operations: [%Operations.Border{color: "#FF0000"}]}} =
               Options.parse("b-5_FF0000")
    end

    test "e-contrast stretches the lightness, and a value makes no difference" do
      for options <- ["e-contrast", "e-contrast-5", "e-contrast-abc"] do
        assert {^options, {:ok, %Pipeline{operations: [%Operations.Equalize{}]}}} =
                 {options, Options.parse(options)}
      end
    end

    test "e-usm reads its radius, sigma, amount and threshold, each with a default" do
      for {value, radius, sigma, amount, threshold} <- [
            {"e-usm", 1, 1, 2, 0.002},
            {"e-usm-2", 2, 1, 2, 0.002},
            {"e-usm-2-3.5", 2, 3.5, 2, 0.002},
            {"e-usm-2-50-1.5", 2, 50, 1.5, 0.002},
            {"e-usm-2.9-50-1-0.1", 2, 50, 1, 0.05},
            {"e-usm-0-2-1-0", nil, 2, 1, 0},
            {"e-usm-0.5-2-1-0", 1, 2, 1, 0},
            {"e-usm-9999-9999-9999-9", 4000, 1000, 1000, 1}
          ] do
        assert {:ok, %Pipeline{operations: [operation]}} = Options.parse(value)
        assert %Operations.Sharpen{method: :unsharp_mask, radius: ^radius} = operation

        assert {operation.sigma, operation.amount, operation.threshold}
               |> Tuple.to_list()
               |> Enum.map(&(&1 / 1)) ==
                 Enum.map([sigma, amount, threshold], &(&1 / 1))
      end
    end

    test "e-usm with a sigma of 0 does nothing, and anything but numbers is an error" do
      assert {:ok,
              %Pipeline{operations: [%Operations.Sharpen{method: :unsharp_mask, amount: +0.0}]}} =
               Options.parse("e-usm-2-0-1-0")

      for value <- ["e-usm-a", "e-usm-2--2-1", "e-usm-2-", "e-usm-1-1-1-0-5", "e-usm-1e999-1"] do
        assert {:error, %Image.Plug.Error{tag: :invalid_option}} = Options.parse(value)
      end
    end

    test "bg adds # if missing and emits Background operation" do
      assert {:ok, %Pipeline{operations: [%Operations.Background{color: "#ff0000"}]}} =
               Options.parse("bg-ff0000")

      # Characters seven and eight of a hex colour are the opacity as a
      # decimal percentage, as far as they are digits (measured on the live
      # CDN, 2026-12-13).
      for {value, color} <- [
            {"FF000050", "#FF000080"},
            {"FF000099", "#FF0000FC"},
            {"FF00009A", "#FF000017"},
            {"FF0000A0", "#FF0000FF"},
            {"FF0000500", "#FF000080"},
            {"FF00005", "#FF0000"},
            {"FF0000ZZ", "#FF0000"},
            {"red", "red"}
          ] do
        assert {:ok, %Pipeline{operations: [%Operations.Background{color: ^color}]}} =
                 Options.parse("bg-" <> value)
      end
    end
  end

  describe "geometry" do
    test "rt-<n> rotates clockwise by any angle, and N<n> counter-clockwise" do
      for {value, angle} <- [
            {"90", 90},
            {"180", 180},
            {"45", 45},
            {"N45", 315},
            {"N90", 270},
            {"45.5", 45.5}
          ] do
        assert {:ok, %Pipeline{operations: [%Operations.Rotate{angle: ^angle}]}} =
                 Options.parse("rt-" <> value)
      end
    end

    test "transparency is black in a JPEG, and the corners rt- exposes are white" do
      assert {:ok,
              %Pipeline{operations: [%Operations.Rotate{jpeg_corners: "white"}], output: output}} =
               Options.parse("rt-45")

      assert output.matte == "black"
    end

    test "rt- with a minus sign or a value that is not a number errors" do
      assert {:ok, %Pipeline{operations: []}} = Options.parse("rt-auto")

      for value <- ["-45", "", "N", "abc"] do
        assert {:error, %Error{tag: :invalid_option}} = Options.parse("rt-" <> value)
      end
    end

    test "rt- in the same stage as the resize rotates first; in a later stage, after" do
      assert {:ok,
              %Pipeline{
                operations: [%Operations.Rotate{before_resize: true}, %Operations.Resize{}]
              }} =
               Options.parse("w-300,rt-45")

      assert {:ok,
              %Pipeline{
                operations: [
                  %Operations.Rotate{},
                  %Operations.Stage{},
                  %Operations.Resize{width: 300}
                ]
              }} =
               Options.parse("rt-45:w-300")

      assert {:ok,
              %Pipeline{
                operations: [
                  %Operations.Resize{width: 300},
                  %Operations.Stage{},
                  %Operations.Rotate{angle: 45}
                ]
              }} =
               Options.parse("w-300:rt-45")
    end

    test "each : stage keeps its own operations, in order, carrying only the output settings" do
      assert {:ok, %Pipeline{operations: operations, output: output}} =
               Options.parse("w-400,h-200,cm-extract,f-png:e-sharpen:w-200,q-60")

      assert [
               %Operations.Resize{fit: :extract, width: 400, height: 200},
               %Operations.Stage{},
               %Operations.Sharpen{},
               %Operations.Stage{},
               %Operations.Resize{width: 200}
             ] = operations

      assert %Operations.Format{type: :png, quality: 60} = output
    end

    test "b-<W>_<color> emits a uniform Border" do
      assert {:ok,
              %Pipeline{
                operations: [
                  %Operations.Border{color: "#000000", top: 5, right: 5, bottom: 5, left: 5}
                ]
              }} = Options.parse("b-5_000000")
    end

    test "b- takes a name, or hex digits with the opacity as a percentage" do
      for {value, color} <- [{"red", "red"}, {"ff000050", "#ff000080"}],
          separator <- ["_", "-"] do
        assert {:ok, %Pipeline{operations: [%Operations.Border{color: ^color}]}} =
                 Options.parse("b-5" <> separator <> value)
      end
    end

    test "b- is not scaled by dpr-, as on ImageKit" do
      assert {:ok, %Pipeline{operations: operations}} = Options.parse("w-100,dpr-2,b-10_red")

      assert %Operations.Border{top: 10} =
               Enum.find(operations, &is_struct(&1, Operations.Border))
    end

    # Measured on the live CDN, 2026-12-13.
    test "a colour ImageKit cannot read leaves out bg- and draws b- black" do
      for value <- ~w(notacolour F00 RED transparent GG0000) do
        assert {:ok, %Pipeline{operations: []}} = Options.parse("bg-" <> value)

        assert {:ok, %Pipeline{operations: [%Operations.Border{color: "#000000", top: 5}]}} =
                 Options.parse("b-5_" <> value)
      end
    end

    test "a border or background ImageKit cannot read is left out" do
      for options <-
            ~w(b-abc_red b-5 b-5_ b-5.5_red b--5_red b-5_FF0000-5 b-5_FF0000_50 bg- bg-FF0000-5) do
        assert {:ok, %Pipeline{operations: []}} = Options.parse(options), options
      end
    end
  end

  describe "overlays" do
    test "oi-<path> emits a single-Layer Draw operation" do
      assert {:ok, %Pipeline{operations: [%Operations.Draw{layers: [layer]}]}} =
               Options.parse("oi-watermarks/logo.png")

      assert layer.source.kind == :path
      assert layer.source.ref =~ "watermarks"
    end
  end

  describe "encoder flags + drop shadow" do
    test "e-shadow with no params emits a default DropShadow operation" do
      assert {:ok, %Pipeline{operations: [%Operations.DropShadow{}]}} = Options.parse("e-shadow")
    end

    test "e-shadow offsets run from -100 to 100, and N is a minus sign" do
      for {value, offset} <- [{"100", 100}, {"-100", -100}, {"N5", -5}] do
        assert {:ok, %Pipeline{operations: [%Operations.DropShadow{dx: ^offset, dy: ^offset}]}} =
                 Options.parse("e-shadow-x-#{value}_y-#{value}")
      end

      for value <- ["101", "-101", "N101", "NN5", "N", "5.5"], axis <- ["x", "y"] do
        assert {:error, %Error{tag: :invalid_option}} =
                 Options.parse("e-shadow-#{axis}-#{value}")
      end
    end

    test "e-shadow with bl-/st-/x-/y-/c- params populates the DropShadow fields" do
      assert {:ok,
              %Pipeline{
                operations: [
                  %Operations.DropShadow{
                    sigma: 4.0,
                    opacity: 0.4,
                    dx: 5,
                    dy: -3,
                    color: [255, 0, 0]
                  }
                ]
              }} = Options.parse("e-shadow-bl-8_st-40_x-5_y--3_c-ff0000")
    end

    test "lo-true sets Format.lossy = false (lossless wire format)" do
      assert {:ok, %Pipeline{output: %{lossy: false}}} = Options.parse("lo-true")
    end

    test "lo-false sets Format.lossy = true" do
      assert {:ok, %Pipeline{output: %{lossy: true}}} = Options.parse("lo-false")
    end

    test "pr-true sets Format.progressive = true" do
      assert {:ok, %Pipeline{output: %{progressive: true}}} = Options.parse("pr-true")
    end

    test "cp-true and cp-false are accepted, and the response is in sRGB" do
      for value <- ["cp-true", "cp-false"] do
        assert {:ok, %Pipeline{operations: [], output: %{color_profile: :srgb}}} =
                 Options.parse(value)
      end

      assert {:error, _reason} = Options.parse("cp-yes")
    end

    test "cp-1 sets chroma_subsampling = :on (4:2:0)" do
      assert {:ok, %Pipeline{output: %{chroma_subsampling: :on}}} = Options.parse("cp-1")
    end

    test "cp-2 sets chroma_subsampling = :off (4:4:4 full chroma)" do
      assert {:ok, %Pipeline{output: %{chroma_subsampling: :off}}} = Options.parse("cp-2")
    end

    test "cp-0 sets chroma_subsampling = :auto" do
      assert {:ok, %Pipeline{output: %{chroma_subsampling: :auto}}} = Options.parse("cp-0")
    end
  end

  # Measured on ik.imagekit.io, 2026-12-12.
  describe "repeated parameters" do
    test "the first of a stage applies" do
      for {repeated, first} <- [
            {"w-100,w-200", "w-100"},
            {"w-200,w-abc", "w-200"},
            {"bl-5,bl-20", "bl-5"},
            {"rt-90,rt-180", "rt-90"},
            {"q-10,q-90", "q-10"},
            {"t-25,t-false", "t-25"},
            {"t-false,t-25", "t-false"},
            {"w-200,h-100,fo-top,fo-bottom", "w-200,h-100,fo-top"},
            {"e-sharpen-5,e-sharpen-20", "e-sharpen-5"},
            {"e-usm-2-2-0.8-0.024,e-usm-6-6-3-0.1", "e-usm-2-2-0.8-0.024"}
          ] do
        assert {repeated, Options.parse(repeated)} == {repeated, Options.parse(first)}
      end
    end

    test "different effects all apply, and so do stages" do
      assert {:ok,
              %Pipeline{
                operations: [%Operations.Adjust{saturation: +0.0}, %Operations.Equalize{}]
              }} =
               Options.parse("e-grayscale,e-contrast")

      assert {:ok,
              %Pipeline{operations: [%Operations.Blur{}, %Operations.Stage{}, %Operations.Blur{}]}} =
               Options.parse("bl-5:bl-20")
    end
  end

  # Measured on ik.imagekit.io, 2026-12-12.
  describe "cm- with c-" do
    test "the crop mode replaces the crop strategy, in either order" do
      for mode <- ~w(extract pad_resize pad_extract),
          strategy <- ~w(maintain_ratio force at_least at_max at_max_enlarge bogus) do
        alone = Options.parse("w-300,h-100,cm-#{mode}")
        assert {:ok, %Pipeline{}} = alone

        for options <- ["c-#{strategy},cm-#{mode}", "cm-#{mode},c-#{strategy}"] do
          assert {options, Options.parse("w-300,h-100,#{options}")} == {options, alone}
        end
      end
    end

    test "each stage keeps its own" do
      assert {:ok,
              %Pipeline{
                operations: [
                  %Operations.Resize{fit: :extract},
                  %Operations.Stage{},
                  %Operations.Resize{fit: :squeeze}
                ]
              }} = Options.parse("w-300,h-100,cm-extract:w-200,h-50,c-force")
    end

    test "an unknown crop mode is refused" do
      for options <- ["c-force,cm-bogus", "cm-bogus,c-force"] do
        assert {:error, %Error{tag: :invalid_option}} = Options.parse("w-300,h-100,#{options}")
      end
    end
  end

  # Measured on ik.imagekit.io, 2026-12-12: the order of the URL is of no
  # matter.
  describe "the order of effects" do
    defp permutations([]) do
      [[]]
    end

    defp permutations(list) do
      for first <- list, rest <- permutations(list -- [first]) do
        [first | rest]
      end
    end

    test "e-sharpen is applied before e-usm, and both apply" do
      for options <- ["e-sharpen-5,e-usm-6-6-3-0.1", "e-usm-6-6-3-0.1,e-sharpen-5"] do
        assert {:ok,
                %Pipeline{
                  operations: [
                    %Operations.Sharpen{method: :lightness, sigma: 5.0},
                    %Operations.Stage{},
                    %Operations.Sharpen{method: :unsharp_mask, sigma: 6.0}
                  ]
                }} = Options.parse(options)
      end
    end

    test "grayscale, blur, sharpen, overlay, contrast, then unsharp mask" do
      effects = [
        "e-usm-2-2-0.8-0.024",
        "e-contrast",
        "oi-logo.png",
        "e-sharpen-5",
        "bl-3",
        "e-grayscale"
      ]

      for order <- permutations(effects) do
        options = Enum.join(order, ",")
        assert {:ok, pipeline} = Options.parse(options)
        assert {:ok, %Pipeline{operations: operations}} = Normaliser.normalise(pipeline)

        assert {^options,
                [
                  %Operations.Adjust{saturation: +0.0},
                  %Operations.Blur{},
                  %Operations.Sharpen{method: :lightness},
                  %Operations.Draw{},
                  %Operations.Stage{},
                  %Operations.Equalize{},
                  %Operations.Sharpen{method: :unsharp_mask}
                ]} = {options, operations}
      end
    end

    test "nothing is split when there is nothing to follow" do
      for {options, kinds} <- [
            {"e-contrast,e-grayscale", [Operations.Adjust, Operations.Equalize]},
            {"e-usm-2-2-0.8-0.024,e-contrast", [Operations.Equalize, Operations.Sharpen]},
            {"e-sharpen-5,bl-3", [Operations.Blur, Operations.Sharpen]}
          ] do
        assert {:ok, %Pipeline{operations: operations}} = Options.parse(options)
        assert {options, Enum.map(operations, & &1.__struct__)} == {options, kinds}
      end
    end
  end

  describe "layers" do
    defp layer(options) do
      {:ok, pipeline} = Options.parse(options)

      pipeline.operations
      |> Enum.find(&is_struct(&1, Operations.Draw))
      |> Map.fetch!(:layers)
      |> hd()
    end

    test "a layer has its source, its position and the operations of its transforms" do
      layer = layer("w-400,l-image,i-logos@@a.png,w-100,h-50,c-force,bl-3,lx-10,ly-N20,l-end")

      assert layer.source.ref == "/logos/a.png"
      assert layer.position == {:inside, {0.0, 0.0, 10}, {1.0, 1.0, -20}}

      assert [
               %Operations.Trim{threshold: 10},
               %Operations.Resize{width: 100, height: 50, fit: :squeeze},
               %Operations.Blur{sigma: 3.0}
             ] = layer.operations
    end

    test "the transforms of the image and of the layer are kept apart" do
      {:ok, pipeline} = Options.parse("l-image,i-a.png,w-100,rt-90,l-end,w-400,f-png")

      assert [%Operations.Resize{width: 400}, %Operations.Draw{}] = pipeline.operations
      assert pipeline.output.type == :png
    end

    test "a layer is trimmed unless it has t-false" do
      assert [%Operations.Trim{}] = layer("l-image,i-a.png,l-end").operations
      assert [%Operations.Trim{threshold: 50}] = layer("l-image,i-a.png,t-50,l-end").operations
      assert [] = layer("l-image,i-a.png,t-false,l-end").operations
    end

    test "a layer may have stages and layers of its own" do
      outer = layer("l-image,i-a.png,t-false,w-200:w-50,l-image,i-b.png,lfo-top,l-end,l-end")

      assert [
               %Operations.Resize{width: 200},
               %Operations.Stage{},
               %Operations.Resize{width: 50},
               %Operations.Draw{} = draw
             ] =
               outer.operations

      assert [%Operations.Draw.Layer{source: %{ref: "/b.png"}}] = draw.layers
    end

    test "of several in a stage the last is drawn; those in stages of their own all are" do
      first = "l-image,i-a.png,l-end"
      second = "l-image,i-b.png,l-end"

      assert Options.parse("#{first},#{second}") == Options.parse(second)

      assert {:ok,
              %Pipeline{operations: [%Operations.Draw{}, %Operations.Stage{}, %Operations.Draw{}]}} =
               Options.parse("#{first}:#{second}")
    end

    test "a mistake in a layer is refused" do
      for contents <- ["w-5", "i-a.png,c-bogus", "i-a.png,f-jpg", "i-a.png,lx-abc"] do
        options = "l-image,#{contents},l-end"

        assert {^options, {:error, %Error{tag: :invalid_option}}} =
                 {options, Options.parse(options)}
      end

      assert {:error, %Error{tag: :unknown_option}} =
               Options.parse("l-image,i-a.png,bogus-1,l-end")

      assert {:error, %Error{tag: :invalid_option}} = Options.parse("l-bogus,i-a,l-end")

      for options <- ["l-text,i-Hi,l-end", "l-image,i-a.png,lm-multiply,l-end"] do
        assert {^options, {:error, %Error{tag: :unsupported_option}}} =
                 {options, Options.parse(options)}
      end
    end
  end

  describe "fl-, r- and o-" do
    test "a flip comes before the rotation and the resize" do
      for {value, direction} <- [{"h", :horizontal}, {"v", :vertical}, {"h_v", :both}] do
        assert {:ok,
                %Pipeline{
                  operations: [%Operations.Flip{direction: ^direction, before_resize: true}]
                }} =
                 Options.parse("fl-#{value}")
      end
    end

    test "a translucent bg- is filled in once, at the end" do
      for options <- ["bg-FF000050", "bg-FF000050,r-20", "rt-20,bg-FF000050,e-grayscale"] do
        assert {:ok, %Pipeline{operations: operations}} = Options.parse(options)

        assert [%Operations.Background{jpeg: :blend}] =
                 Enum.filter(operations, &is_struct(&1, Operations.Background))

        assert %Operations.Background{} = List.last(operations)
      end

      assert {:ok, %Pipeline{operations: [%Operations.Resize{background: :transparent} | _]}} =
               Options.parse("w-9,h-9,cm-pad_resize,bg-FF000050")
    end

    test "bg- colours the corners of a rotation" do
      for {options, white, color} <- [
            {"rt-20", "white", nil},
            {"rt-20,bg-FF0000", nil, "#FF0000"},
            {"rt-20,bg-FF000050", nil, "#ff000080"},
            {"rt-20,bg-40404050", nil, "#80808080"},
            {"rt-20,w-9,bg-FF0000,e-grayscale", nil, "#FF0000"},
            {"rt-20,bg-FF0000,e-grayscale", nil, "#363636FF"},
            {"rt-20,bg-FF000050,e-grayscale", nil, "#6c6c6c80"}
          ] do
        assert {:ok, %Pipeline{operations: operations}} = Options.parse(options)

        assert %Operations.Rotate{jpeg_corners: ^white, opaque_corners: ^color} =
                 Enum.find(operations, &is_struct(&1, Operations.Rotate))
      end
    end

    # Pixels measured on the live CDN (2026-12-13), on an opaque photo and on a
    # transparent logo.
    test "a translucent bg- colours what it adds to an opaque image, and lies behind one with transparency, under the border" do
      opaque = Image.new!(40, 40, color: [120, 90, 60])
      clear = Image.new!(40, 40, color: [0, 0, 0, 0])

      for {source, options, point, expected} <- [
            {opaque, "rt-20,bg-40404050", {0, 0}, [127, 127, 127, 128]},
            {opaque, "rt-20,bg-FF000050,e-grayscale", {0, 0}, [108, 108, 108, 128]},
            {opaque, "w-40,rt-20,bg-FF000050,e-grayscale", {0, 0}, [125, 125, 125, 128]},
            {opaque, "w-40,h-30,cm-pad_resize,bg-FF000050,e-grayscale", {0, 0},
             [54, 54, 54, 128]},
            {opaque, "w-40,h-30,cm-pad_resize,rt-20,bg-FF000050,e-grayscale", {0, 15},
             [107, 107, 107, 128]},
            {opaque, "w-40,h-30,cm-pad_resize,rt-20,bg-FF000080,e-grayscale", {0, 15},
             [67, 67, 67, 204]},
            {opaque, "b-2_0000FF50,bg-FF000050", {0, 0}, [0, 0, 255, 128]},
            {opaque, "rt-20,r-5,bg-40404050", {6, 0}, [104, 104, 104, 191]},
            {clear, "rt-20,bg-FF000050,e-grayscale", {0, 0}, [255, 0, 0, 128]},
            {clear, "w-40,h-30,cm-pad_resize,bg-FF000050,e-grayscale", {0, 0}, [255, 0, 0, 128]},
            {clear, "b-2_0000FF50,bg-FF000050", {0, 0}, [0, 0, 255, 128]},
            {clear, "b-2_0000FF50,bg-FF000050,e-grayscale", {10, 10}, [255, 0, 0, 128]}
          ] do
        {:ok, pipeline} = Options.parse(options)
        {:ok, pipeline} = Normaliser.normalise(pipeline)
        {:ok, image} = Interpreter.execute(pipeline, source, output_format: :png)
        {x, y} = point
        actual = Image.get_pixel!(image, x, y)

        assert length(actual) == length(expected), options

        for {value, wanted} <- Enum.zip(actual, expected) do
          assert_in_delta value, wanted, 2, options
        end
      end
    end

    # A later stage starts from an image with transparency, which `bg-` lies
    # behind (measured on the live CDN, 2026-12-13).
    test "a translucent bg- in a later stage lies behind the transparency of the stage before" do
      opaque = Image.new!(40, 40, color: [120, 90, 60])

      for options <- ["rt-20:bg-40404050", "rt-20:rt-20,bg-40404050"] do
        {:ok, pipeline} = Options.parse(options)

        assert Enum.any?(pipeline.operations, &match?(%Operations.Stage{group?: false}, &1))

        {:ok, pipeline} = Normaliser.normalise(pipeline)
        {:ok, image} = Interpreter.execute(pipeline, opaque, output_format: :png)
        {least, _where} = Vix.Vips.Operation.min!(image[3])

        assert least >= 127, options
      end
    end

    test "corners are cut off last, and bg- colours them" do
      assert {:ok,
              %Pipeline{
                operations: [
                  %Operations.Background{},
                  %Operations.Opacity{factor: 0.5},
                  %Operations.Stage{},
                  %Operations.Rounded{radius: 20, circle: true},
                  %Operations.Stage{},
                  %Operations.Background{color: color}
                ]
              }} = Options.parse("r-20,o-50,bg-00FF00")

      assert color == "#00FF00"

      assert {:ok, %Pipeline{operations: [%Operations.Rounded{radius: :max}]}} =
               Options.parse("r-max")

      assert {:ok, %Pipeline{operations: []}} = Options.parse("r-0")
    end

    # Measured on the live CDN, 2026-12-13.
    test "with b-, r- cuts the image back to the sides the URL set" do
      for {options, cut} <- [
            {"w-300,b-10_red,r-40", %{border: 10, sides: :width}},
            {"h-100,b-10_red,r-40", %{border: 10, sides: :height}},
            {"w-300,h-100,b-5_red,r-max", %{border: 5, sides: :both}},
            {"b-10_red,r-40", nil},
            {"w-300,r-40", nil},
            {"w-300,b-10_red:r-40", nil}
          ] do
        assert {:ok, %Pipeline{operations: operations}} = Options.parse(options)

        assert %Operations.Rounded{cut: ^cut} =
                 Enum.find(operations, &is_struct(&1, Operations.Rounded)),
               options
      end
    end

    test "other values are refused" do
      for options <- ["fl-x", "fl-", "r-abc", "r--1", "o-101", "o--1", "o-x"] do
        assert {^options, {:error, %Error{tag: :invalid_option}}} =
                 {options, Options.parse(options)}
      end
    end
  end

  test "an image is trimmed after it is rotated" do
    assert {:ok,
            %Pipeline{
              operations: [
                %Operations.Rotate{},
                %Operations.Stage{},
                %Operations.Trim{},
                %Operations.Resize{}
              ]
            }} =
             Options.parse("t-10,rt-30,w-100")
  end

  describe "unsupported / unknown" do
    test "n- (named transform) returns :unsupported_option" do
      assert {:error, %Error{tag: :unsupported_option}} = Options.parse("n-my_named")
    end

    test "t-true and t-<1..99> trim by the corner colour; t-false turns trimming off" do
      assert {:ok,
              %Pipeline{operations: [%Operations.Trim{mode: :border, threshold: 10, color: nil}]}} =
               Options.parse("t-true")

      assert {:ok, %Pipeline{operations: [%Operations.Trim{threshold: 25}]}} =
               Options.parse("t-25")

      assert {:ok, %Pipeline{operations: []}} = Options.parse("t-false")

      for value <- ["0", "100", "-5", "abc", ""] do
        assert {:error, %Error{tag: :invalid_option}} = Options.parse("t-" <> value)
      end
    end

    test "unknown key strict=true returns :unknown_option" do
      assert {:error, %Error{tag: :unknown_option}} = Options.parse("notarealkey-1")
    end

    test "unknown key strict=false ignored" do
      assert {:ok, %Pipeline{operations: []}} = Options.parse("notarealkey-1", strict?: false)
    end
  end

  describe "round-trip canonical ordering" do
    test "rotate -> resize -> background -> border -> blur -> sharpen -> contrast" do
      {:ok, pipeline} =
        Options.parse("bl-2,e-sharpen-20,e-contrast,b-2_ffffff,bg-000000,w-200,cm-extract,rt-90")

      kinds = Enum.map(pipeline.operations, & &1.__struct__)

      assert kinds == [
               Operations.Rotate,
               Operations.Resize,
               Operations.Background,
               Operations.Border,
               Operations.Blur,
               Operations.Sharpen,
               Operations.Stage,
               Operations.Equalize
             ]
    end
  end
end
