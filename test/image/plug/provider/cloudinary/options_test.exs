defmodule Image.Plug.Provider.Cloudinary.OptionsTest do
  use ExUnit.Case, async: true
  doctest Image.Plug.Provider.Cloudinary.Options

  alias Image.Plug.{Error, Pipeline}
  alias Image.Plug.Pipeline.{Interpreter, Normaliser, Operations}
  alias Image.Plug.Provider.Cloudinary.Options

  describe "sizing" do
    test "w + h" do
      assert {:ok, %Pipeline{operations: [%Operations.Resize{width: 200, height: 100}]}} =
               Options.parse("w_200,h_100")
    end

    test "every resize works its box out in whole pixels" do
      for options <- ["w_200", "c_fill,w_100,h_201", "c_fit,h_103", "c_pad,w_10,h_10"] do
        assert {:ok, %Pipeline{operations: [%Operations.Resize{whole_pixels?: true}]}} =
                 Options.parse(options)
      end
    end

    test "c_crop x_/y_ are the region's top-left corner, with no gravity or g_north_west" do
      for options <- ["w_300,h_60,c_crop,x_100,y_50", "w_300,h_60,c_crop,g_north_west,x_100,y_50"] do
        assert {:ok,
                %Pipeline{
                  operations: [
                    %Operations.Resize{fit: :extract, gravity: {:crop_offset, 100, 50}}
                  ]
                }} =
                 Options.parse(options)
      end

      assert {:ok, %Pipeline{operations: [%Operations.Resize{gravity: {:crop_offset, 100, 0}}]}} =
               Options.parse("w_300,h_60,c_crop,x_100")
    end

    test "c_ values map to canonical fit atoms" do
      mapping = [
        {"scale", :squeeze},
        {"fit", :contain},
        {"limit", :scale_down},
        {"fill", :cover},
        {"lfill", :crop},
        {"crop", :extract},
        {"thumb", :cover},
        {"pad", :pad},
        {"mfit", :scale_up},
        {"lpad", :pad_scale_down},
        {"mpad", :pad_unscaled}
      ]

      for {wire, atom} <- mapping do
        assert {:ok, %Pipeline{operations: [%Operations.Resize{fit: ^atom}]}} =
                 Options.parse("w_100,c_#{wire}")
      end
    end

    # Every status is that of the live CDN.
    test "a gravity that chooses what to keep needs a mode that crops" do
      for gravity <- [
            "auto",
            "auto:subject",
            "auto:classic",
            "face",
            "faces",
            "xy_center,x_9,y_9"
          ] do
        for crop <- ["crop", "fill", "lfill", "thumb"] do
          for size <- ["w_100,h_100", "w_100", "h_100"] do
            assert {:ok, _pipeline} = Options.parse("c_#{crop},#{size},g_#{gravity}")
          end
        end

        for crop <- ~w(scale fit limit mfit pad lpad mpad imagga_crop imagga_scale),
            options <- ["c_#{crop},w_100,h_100,g_#{gravity}", "g_#{gravity},w_100,c_#{crop}"] do
          assert {:error, %Error{tag: :invalid_option}} = Options.parse(options)
        end

        assert {:error, %Error{tag: :invalid_option}} = Options.parse("w_100,g_#{gravity}")

        # There is nothing to crop without a size.
        for options <- ["g_#{gravity}", "c_fit,g_#{gravity}", "c_fill,w_100/g_#{gravity}"] do
          assert {:ok, _pipeline} = Options.parse(options)
        end
      end
    end

    test "a compass gravity goes with every mode" do
      for crop <- ~w(scale fit limit mfit pad lpad mpad fill lfill crop thumb imagga_crop),
          gravity <- ["north", "south_east", "center"] do
        assert {:ok, _pipeline} = Options.parse("c_#{crop},w_100,h_100,g_#{gravity}")
      end

      assert {:ok, _pipeline} = Options.parse("w_100,g_north")
    end

    test "c_fill_pad needs g_auto" do
      for options <- ["c_fill_pad,w_100,h_100,g_auto", "c_fill_pad,w_100,g_auto:subject"] do
        assert {:ok, %Pipeline{operations: [%Operations.Resize{fit: :pad}]}} =
                 Options.parse(options)
      end

      assert {:ok, _pipeline} = Options.parse("c_fill_pad")

      for options <- ["c_fill_pad,w_100", "c_fill_pad,w_9,g_face", "c_fill_pad,w_9,g_north"] do
        assert {:error, %Error{tag: :invalid_option}} = Options.parse(options)
      end
    end

    test "an overlay takes any gravity" do
      assert {:ok, _pipeline} = Options.parse("l_logo,w_50,g_face")
    end

    test "g_xy_center with decimal x_/y_ is a relative focal point (an extension)" do
      assert {:ok, %Pipeline{operations: [%Operations.Resize{gravity: {:focal, +0.25, +0.75}}]}} =
               Options.parse("w_100,c_fill,g_xy_center,x_0.25,y_0.75")
    end

    test "integer x/y are a focal point in source pixels, as the CDN takes them" do
      assert {:ok, %Pipeline{operations: [%Operations.Resize{gravity: {:pixel, 300, 0}}]}} =
               Options.parse("w_100,c_fill,g_xy_center,x_300,y_0")
    end

    for {x, y} <- [{"300", "0.5"}, {"0.5", "300"}] do
      test "mixing pixel and relative x/y (#{x}, #{y}) errors" do
        assert {:error, %Error{tag: :invalid_option}} =
                 Options.parse("w_100,c_fill,g_xy_center,x_" <> unquote(x) <> ",y_" <> unquote(y))
      end
    end

    for value <- ["-1", "1.5", "abc", "1e2", "0.5.5", ""] do
      test "malformed focal coordinate #{inspect(value)} errors" do
        assert {:error, %Error{tag: :invalid_option}} =
                 Options.parse("w_100,c_fill,g_xy_center,x_" <> unquote(value) <> ",y_10")
      end
    end

    test "g_north maps to gravity :north" do
      assert {:ok, %Pipeline{operations: [%Operations.Resize{gravity: :north}]}} =
               Options.parse("w_100,c_fill,g_north")
    end

    test "g_face and g_faces fall back to north, or to the gravity after them" do
      for {gravity, fallback} <- [
            {"g_face", :north},
            {"g_faces", :north},
            {"g_face:", :north},
            {"g_face:face", :north},
            {"g_face:center", :center},
            {"g_faces:north", :north},
            {"g_face:center:north", :north},
            {"g_face:north:center", :north},
            {"g_face:auto", :auto},
            {"g_face:auto:subject:faces:50", :auto},
            {"g_face:center:auto", :auto},
            {"g_face:xy_center", {:pixel, 0, 0}}
          ] do
        assert {:ok, %Pipeline{operations: [resize]}} =
                 Options.parse("w_100,h_100,c_fill," <> gravity)

        assert {gravity, resize.gravity, resize.face_fallback} == {gravity, :face, fallback}
      end
    end

    test "g_face:xy_center falls back to the point x and y give" do
      assert {:ok, %Pipeline{operations: [resize]}} =
               Options.parse("c_crop,w_300,h_200,g_face:xy_center,x_400,y_300")

      assert {resize.gravity, resize.face_fallback} == {:face, {:pixel, 400, 300}}
    end

    test "g_auto takes an algorithm, focal gravities, an area, an aggressiveness and thirds_0" do
      for gravity <- [
            "g_auto",
            "g_auto:",
            "g_auto:subject",
            "g_auto:classic:faces:20:thirds_0",
            "g_auto:50:faces",
            "g_auto:101",
            "g_auto:faces_avoid",
            "g_auto:dog:cat",
            "g_auto:leg-warmer",
            "g_auto:aoi_10_10_100_100",
            "g_auto:subject:classic"
          ] do
        result = Options.parse("w_100,h_100,c_fill," <> gravity)

        assert {^gravity, {:ok, %Pipeline{operations: [%Operations.Resize{gravity: :auto}]}}} =
                 {gravity, result}
      end
    end

    test "a g_face fallback or g_auto qualifier the live CDN refuses is an invalid option" do
      for gravity <- [
            "g_face:south",
            "g_face:north_east",
            "g_face:centre",
            "g_face:North",
            "g_face:bogus",
            "g_face:auto:center",
            "g_faces:auto:center",
            "g_Face",
            "g_auto:custom",
            "g_auto:-1",
            "g_auto:FACES",
            "g_auto:Subject",
            "g_auto:north",
            "g_auto:aoi_10_10",
            "g_auto:aoi_0.5_0.5_0.1_0.1",
            "g_auto:aoi_1_1_1_1:aoi_2_2_2_2"
          ] do
        result = Options.parse("w_100,h_100,c_fill," <> gravity)
        assert {^gravity, {:error, %Error{tag: :invalid_option}}} = {gravity, result}
      end
    end

    test "g_xy_center without x and y is the top left" do
      assert {:ok, %Pipeline{operations: [%Operations.Resize{gravity: {:pixel, 0, 0}}]}} =
               Options.parse("w_100,h_100,c_fill,g_xy_center")
    end

    # `dpr_1000,w_10` is 10000 pixels wide on the live CDN.
    test "dpr has no cap of its own" do
      assert {:ok, %Pipeline{operations: [%Operations.Resize{dpr: 1000}]}} =
               Options.parse("w_10,dpr_1000")
    end

    test "dpr_auto is the client's hint rounded up, as a decimal, and 1.0 without one" do
      for {hint, dpr} <- [
            {nil, 1.0},
            {"2", 2.0},
            {"1.37", 2.0},
            {" 1.5 ", 2.0},
            {"8", 8.0},
            {"abc", 1.0},
            {"-2", 1.0},
            {"0.01", 1.0}
          ] do
        assert {:ok, %Pipeline{operations: [%Operations.Resize{dpr: ^dpr}], vary: vary}} =
                 Options.parse("w_100,dpr_auto", client_dpr: hint)

        assert vary == ["DPR", "Sec-CH-DPR"]
      end

      assert {:ok, %Pipeline{vary: []}} = Options.parse("w_100,dpr_2", client_dpr: "3")
    end

    # A decimal stays a float, which `c_fit` and `c_limit` round by.
    test "dpr_ may be a decimal" do
      for {value, dpr} <- [{"2.0", 2.0}, {"1.5", 1.5}, {"0.5", 0.5}, {"2.", 2.0}, {"9.5", 9.5}] do
        assert {:ok,
                %Pipeline{
                  operations: [%Operations.Resize{dpr: ^dpr}],
                  output: %Operations.Format{dpr: ^dpr}
                }} =
                 Options.parse("w_100,dpr_" <> value)
      end

      for value <- ["", "0", "-1", ".5", "2.0.0", "1e1", "abc"] do
        assert {:error, %Error{tag: :invalid_option}} = Options.parse("w_100,dpr_" <> value)
      end
    end

    test "a side with a decimal point is relative to the image, to two decimals" do
      for {options, width, height} <- [
            {"w_0.5", 0.5, 0.5},
            {"h_0.339", 0.33, 0.33},
            {"w_0.29", 0.29, 0.29},
            {"w_1.0", 1.0, 1.0},
            {"w_0.5,h_0.25", 0.5, 0.25},
            {"w_0.5,h_1", 0.5, 1}
          ] do
        assert {:ok, %Pipeline{operations: [%Operations.Resize{width: w, height: h}]}} =
                 Options.parse(options)

        assert {options, w, h} ==
                 {options, {:relative, width, :down}, {:relative, height, :down}}
      end

      for value <- ["", ".5", "0.5.5", "1e2", "0", "-", "-abc", "--1"] do
        assert {:error, %Error{tag: :invalid_option}} = Options.parse("w_" <> value)
      end
    end

    # Measured on the live CDN, 2026-12-13.
    test "a negative side is one pixel whatever the density, and so is a missing other side" do
      source = Image.new!(864, 576, color: [40, 80, 120])

      for {options, width, height} <- [
            {"w_-300", 1, 1},
            {"h_-200", 1, 1},
            {"w_-0", 1, 1},
            {"w_-0.5", 1, 1},
            {"w_-300,dpr_2.0", 1, 1},
            {"w_-300,h_-200", 1, 1},
            {"w_-300,h_200", 1, 200},
            {"w_300,h_-200", 300, 1},
            {"w_-300,h_200,dpr_2.0", 1, 400},
            {"w_-300,h_200,c_fill", 1, 200},
            {"w_-300,h_200,c_crop", 1, 200},
            {"w_-300,h_200,c_pad", 1, 200},
            {"w_-300,h_200,c_fit", 1, 1},
            {"w_-300,c_limit", 1, 1}
          ] do
        {:ok, pipeline} = Options.parse(options)
        {:ok, pipeline} = Normaliser.normalise(pipeline)
        {:ok, image} = Interpreter.execute(pipeline, source, output_format: :png)

        assert {options, {Image.width(image), Image.height(image)}} ==
                 {options, {width, height}}
      end
    end

    test "no side may be over 65,500 pixels" do
      assert {:ok, %Pipeline{output: %Operations.Format{max_side: 65_500}}} =
               Options.parse("w_100")
    end

    # A pixel on the live CDN in c_crop and c_scale, and a 400 in c_fill.
    test "a relative side under 0.01 is 0, and only c_crop and c_scale take it" do
      for options <- ["w_0.0", "c_scale,w_0.001", "c_crop,w_0.009,h_0.5"] do
        assert {:ok, %Pipeline{operations: [%Operations.Resize{width: {:relative, +0.0, :down}}]}} =
                 Options.parse(options)
      end

      assert {:error, %Error{tag: :invalid_option}} = Options.parse("c_fill,w_0.0,h_100")
    end

    test "a relative side is rounded to the nearest pixel when dpr_ scales it" do
      for {options, rounding} <- [
            {"w_0.33,h_0.77", :down},
            {"w_0.33,h_0.77,dpr_1.0", :nearest},
            {"w_0.33,h_0.77,dpr_2.0", :nearest},
            {"w_0.33,h_0.77/dpr_2.0", :nearest}
          ] do
        assert {:ok, %Pipeline{operations: [resize | _]}} = Options.parse(options)

        assert {options, resize.width, resize.height} ==
                 {options, {:relative, 0.33, rounding}, {:relative, 0.77, rounding}}
      end
    end

    test "c_fit and c_limit round the box toward the image with a dpr_ written as a decimal" do
      for {options, box_rounding} <- [
            {"w_0.41,h_0.41,c_fit,dpr_1.0", :toward_source},
            {"w_355,c_limit,dpr_1.37", :toward_source},
            {"w_0.41,c_fit/dpr_2.0", :toward_source},
            {"w_0.41,h_0.41,c_fit,dpr_2", :nearest},
            {"w_0.41,h_0.41,c_fit", :nearest},
            {"w_0.41,h_0.41,c_pad,dpr_2.0", :nearest},
            {"w_0.41,h_0.41,c_scale,dpr_2.0", :nearest},
            {"w_0.41,h_0.41,c_fill,dpr_2.0", :nearest}
          ] do
        assert {:ok, %Pipeline{operations: [resize | _]}} = Options.parse(options)
        assert {options, resize.box_rounding} == {options, box_rounding}
      end
    end

    test "g_, x_ and y_ place the image in the padding" do
      for mode <- ["c_pad", "c_lpad", "c_mpad", "c_fill_pad,g_auto"],
          {options, x_position, y_position} <- [
            {"", {:center_up, 0}, {:center_up, 0}},
            {",x_7,y_-5", {:center_up, 7}, {:center_up, -5}}
          ] do
        assert {:ok, %Pipeline{operations: [%Operations.Resize{} = resize]}} =
                 Options.parse("w_300,h_273,#{mode}#{options}")

        assert {options, resize.x_position, resize.y_position} ==
                 {options, x_position, y_position}
      end

      for {options, x_position, y_position} <- [
            {"g_north", {:center_up, 0}, {:start, 0}},
            {"g_north,y_20,dpr_2.0", {:center_up, 0}, {:start, 20}},
            {"g_south_east,x_5,y_3", {:end, 5}, {:end, 3}},
            {"g_west,y_3", {:start, 0}, {:center_up, 3}},
            {"g_center", {:center_up, 0}, {:center_up, 0}}
          ] do
        assert {:ok, %Pipeline{operations: [%Operations.Resize{} = resize]}} =
                 Options.parse("c_pad,w_300,h_273," <> options)

        assert {options, resize.x_position, resize.y_position} ==
                 {options, x_position, y_position}
      end
    end

    test "x_ and y_ in the padding are relative when the sides are" do
      for {options, x_position} <- [
            {"w_0.5,x_0.1", {:center_up, {:relative, 0.1}}},
            {"w_0.5,g_east,x_-0.1", {:end, {:relative, -0.1}}},
            {"w_0.5,x_30", {:center_up, {:relative, 30}}}
          ] do
        assert {:ok, %Pipeline{operations: [%Operations.Resize{x_position: ^x_position}]}} =
                 Options.parse("c_pad," <> options)
      end

      for options <- ["w_300,x_0.1", "w_300,y_0.1", "w_300,x_+5", "w_300,x_20p", "w_300,x_"] do
        assert {:error, %Error{tag: :invalid_option}} = Options.parse("c_pad," <> options)
      end
    end

    test "a negative x_ or y_, or a relative one above 1, is for padding and c_crop alone" do
      for mode <- ["c_fill,g_xy_center"],
          offset <- ["x_-5,y_5", "x_5,y_-5", "x_1.5,y_0.5", "x_0.5,y_-0.5"] do
        assert {:error, %Error{tag: :invalid_option}} =
                 Options.parse("w_100,h_100,#{mode},#{offset}")
      end
    end

    test "c_crop x_/y_ with a decimal point are relative to the image" do
      assert {:ok, %Pipeline{operations: [%Operations.Resize{gravity: gravity}]}} =
               Options.parse("w_0.5,h_0.5,c_crop,x_0.1")

      assert gravity == {:crop_offset, {:relative, 0.1}, 0}
    end

    test "a decimal in c_crop makes all of its sides and offsets relative, to two decimals" do
      assert {:ok, %Pipeline{operations: [%Operations.Resize{} = resize]}} =
               Options.parse("c_crop,w_300,h_0.5,x_1,y_0.119")

      assert resize.width == {:relative, 300.0, :down}
      assert resize.height == {:relative, 0.5, :down}
      assert resize.gravity == {:crop_offset, {:relative, 1.0}, {:relative, 0.11}}
    end

    test "c_crop keeps its gravity and puts its offsets in :x_position and :y_position" do
      for {options, gravity, x, y} <- [
            {"g_north,x_10,y_20", :north, {:center_up, 10}, {:start, 20}},
            {"g_south_east,x_10", :south_east, {:end, 10}, {:end, 0}},
            {"g_center,x_-10", :center, {:start, -10}, {:start, 0}},
            {"g_east,x_0.1", :east, {:end, {:relative, 0.1}}, {:center_up, 0}}
          ] do
        assert {:ok, %Pipeline{operations: [%Operations.Resize{} = resize]}} =
                 Options.parse("c_crop,w_300,h_200," <> options)

        assert {options, resize.gravity, resize.x_position, resize.y_position} ==
                 {options, gravity, x, y}
      end
    end

    test "c_crop with g_auto or g_face ignores its offsets" do
      for gravity <- ["g_auto", "g_face"] do
        assert {:ok, %Pipeline{operations: [%Operations.Resize{} = resize]}} =
                 Options.parse("c_crop,w_300,h_200,x_-10,y_20," <> gravity)

        assert {resize.x_position, resize.y_position} == {{:center, 0}, {:center, 0}}
      end
    end

    test "r_, bo_, o_ and q_ read decimals as Cloudinary does" do
      assert {:ok, %Pipeline{operations: [%Operations.Rounded{radius: 10}]}} =
               Options.parse("r_10.5")

      assert {:ok, %Pipeline{operations: []}} = Options.parse("r_0.5")

      assert {:ok, %Pipeline{operations: [%Operations.Border{top: 2}]}} =
               Options.parse("bo_2.5px_solid_red")

      assert {:ok, %Pipeline{operations: [%Operations.Opacity{factor: 0.505}]}} =
               Options.parse("o_50.5")

      assert {:ok, %Pipeline{operations: []}} = Options.parse("o_100.0")
      assert {:ok, %Pipeline{output: %Operations.Format{quality: 85}}} = Options.parse("q_0.4")
      assert {:ok, %Pipeline{output: %Operations.Format{quality: 1}}} = Options.parse("q_1.9")
      assert {:ok, %Pipeline{output: %Operations.Format{quality: 80}}} = Options.parse("q_80.5")

      for options <- ["r_-1", "r_abc", "o_100.5", "o_-1", "q_1e1", "q_+5", "q_.5"] do
        assert {options, {:error, :invalid_option}} ==
                 {options,
                  options
                  |> Options.parse()
                  |> error_tag()}
      end
    end

    # Measured on the live CDN, 2026-12-13: each is a 400 there.
    test "a number written with a plus sign is refused" do
      for options <- [
            "w_+300",
            "w_300,h_+200,c_fill",
            "a_+90",
            "c_thumb,g_face,w_100,h_100,z_+0.5",
            "e_blur:+300",
            "e_brightness:+30",
            "e_sharpen:+100",
            "e_saturation:+20",
            "e_gamma:+20",
            "e_pixelate:+20",
            "e_pixelate_faces:+20",
            "e_vignette:+50",
            "e_auto_brightness:+50",
            "e_fade:+0"
          ] do
        assert {options, {:error, :invalid_option}} ==
                 {options,
                  options
                  |> Options.parse()
                  |> error_tag()}
      end
    end

    # The live CDN reads these as the number without the sign.
    test "contrast, replace_color, trim and cartoonify read a plus sign" do
      for {signed, unsigned} <- [
            {"e_contrast:+60", "e_contrast:60"},
            {"e_replace_color:blue:+10:red", "e_replace_color:blue:10:red"},
            {"e_trim:+30", "e_trim:30"},
            {"e_cartoonify:50:+20", "e_cartoonify:50:20"}
          ] do
        assert {signed, Options.parse(signed)} == {signed, Options.parse(unsigned)}
      end
    end

    defp error_tag({:error, %Error{tag: tag}}) do
      {:error, tag}
    end

    defp error_tag(other) do
      other
    end
  end

  describe "format" do
    test "f_jpg/png/webp/avif/jxl/gif" do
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
                 Options.parse("f_#{wire}")
      end
    end

    # Measured on the live CDN, 2026-12-13: Cloudinary refuses both.
    test "f_ is read as written and an unknown one is refused" do
      for f <- ["PNG", "bogus"] do
        assert {:error, %Error{tag: :invalid_option}} = Options.parse("f_" <> f)
      end
    end

    test "f_auto sets type :auto" do
      assert {:ok, %Pipeline{output: %Operations.Format{type: :auto}}} = Options.parse("f_auto")
    end

    # Measured on the live CDN, 2026-12-15.
    test "f_auto prefers JPEG XL to AVIF and WebP" do
      assert {:ok, %Pipeline{output: %Operations.Format{auto_types: [:jxl, :avif, :webp]}}} =
               Options.parse("f_auto")
    end

    test "q_<int> in 1..100" do
      assert {:ok, %Pipeline{output: %Operations.Format{quality: 85}}} = Options.parse("q_85")
    end

    test "q_auto leaves the encoder default and sets compression :fast" do
      assert {:ok, %Pipeline{output: %Operations.Format{compression: :fast}}} =
               Options.parse("q_auto")

      assert {:ok, %Pipeline{output: %Operations.Format{compression: :fast}}} =
               Options.parse("q_auto:eco")
    end

    # Measured on res.cloudinary.com, 2026-12-13.
    test "q_ reads its value and chroma as Cloudinary does" do
      for {value, quality, chroma} <- [
            {"150", 100, :source},
            {"-5", 100, :source},
            {"99.9", 99, :source},
            {"0", 85, :source},
            {"80:444", 80, :off},
            {"80:420", 80, :on},
            {"80:422", 80, :on},
            {"80:440", 80, :on},
            {"auto:good:444", 85, :off},
            {"auto:420", 85, :on},
            {"auto:", 85, :source}
          ] do
        assert {:ok, %Pipeline{output: %Operations.Format{} = output}} =
                 Options.parse("q_" <> value)

        assert {output.quality, output.chroma_subsampling} == {quality, chroma}, value
      end

      for value <- ~w(80:411 80:400 80: 80:444:1 auto:bogus auto:420:444 abc) do
        assert {:error, %Error{tag: :invalid_option}} = Options.parse("q_" <> value), value
      end
    end
  end

  describe "effects" do
    # Measured on res.cloudinary.com, 2026-12-12.
    test "e_pixelate:<n> is a block of n pixels, up to 200, that grows with dpr_" do
      for {options, block} <- [
            {"e_pixelate:20", 20},
            {"e_pixelate:1", 1},
            {"e_pixelate:0", 1},
            {"e_pixelate:-5", 1},
            {"e_pixelate:200", 200},
            {"e_pixelate:201", 200},
            {"e_pixelate:999999999", 200},
            {"w_300,dpr_2.0,e_pixelate:20", 40},
            {"e_pixelate:20,dpr_0.5,w_300", 10},
            {"w_300,dpr_2.0,e_pixelate:150", 200},
            {"w_300,dpr_2.0,e_pixelate:0", 1}
          ] do
        assert {:ok, %Pipeline{operations: operations}} = Options.parse(options)
        assert %Operations.Pixelate{scale: scale} = List.last(operations)
        assert {options, round(1 / scale)} == {options, block}

        faces = String.replace(options, "e_pixelate", "e_pixelate_faces")
        assert {:ok, %Pipeline{operations: operations}} = Options.parse(faces)
        assert %Operations.PixelateFaces{scale: ^scale} = List.last(operations)
      end
    end

    test "e_pixelate without a value sizes the blocks from the image" do
      for {options, ratio} <- [{"e_pixelate", 1}, {"w_300,dpr_2.0,e_pixelate", 2}] do
        assert {:ok, %Pipeline{operations: operations}} = Options.parse(options)
        assert %Operations.Pixelate{scale: {:auto, scale}} = List.last(operations)
        assert scale == ratio
      end

      assert {:ok, %Pipeline{operations: [%Operations.PixelateFaces{scale: {:auto, _ratio}}]}} =
               Options.parse("e_pixelate_faces")
    end

    test "e_pixelate refuses a value that is not a whole number" do
      for value <- ["2.5", "abc", "20px"], effect <- ["e_pixelate", "e_pixelate_faces"] do
        assert {:error, %Error{tag: :invalid_option}} = Options.parse("#{effect}:#{value}")
      end
    end

    # Measured on res.cloudinary.com, 2026-12-12: a true gaussian of sigma
    # n / 100, over encoded values with the edge pixels repeated. 0 and 1
    # do nothing and anything over 2000 is 2000.
    test "e_blur:<n> is a full gaussian of sigma n / 100" do
      for {value, sigma} <- [
            {0, 0.0},
            {1, 0.0},
            {50, 0.5},
            {300, 3.0},
            {2000, 20.0},
            {5000, 20.0}
          ] do
        assert {:ok, %Pipeline{operations: [blur]}} = Options.parse("e_blur:#{value}")
        assert blur == %Operations.Blur{sigma: sigma, mask: :full}
      end
    end

    test "e_blur with no value defaults to 100 → sigma 1.0" do
      assert {:ok, %Pipeline{operations: [%Operations.Blur{sigma: 1.0, mask: :full}]}} =
               Options.parse("e_blur")
    end

    test "e_sharpen:N is a sigma of N / 100, up to 2000" do
      for {level, sigma} <- [{50, 0.5}, {100, 1.0}, {2000, 20.0}, {9000, 20.0}] do
        assert {:ok,
                %Pipeline{operations: [%Operations.Sharpen{method: :unsharp_mask} = operation]}} =
                 Options.parse("e_sharpen:#{level}")

        assert operation.sigma == sigma
        assert_in_delta operation.amount, 1 / (1 + 1 / (2 * :math.pi() * sigma * sigma)), 1.0e-9
      end
    end

    test "e_sharpen:0 does nothing, and e_sharpen has its own mask" do
      assert {:ok,
              %Pipeline{operations: [%Operations.Sharpen{method: :unsharp_mask, amount: +0.0}]}} =
               Options.parse("e_sharpen:0")

      assert {:ok,
              %Pipeline{
                operations: [%Operations.Sharpen{sigma: 1.5, amount: 1.0, threshold: 0.025}]
              }} =
               Options.parse("e_sharpen")
    end

    test "e_brightness/contrast/saturation/gamma adjustments" do
      for {options, adjust} <- [
            {"e_brightness:20", %Operations.Adjust{method: :hsl, brightness: 1.2}},
            {"e_contrast:10", %Operations.Adjust{method: :hsl, contrast: 1.1}},
            {"e_saturation:-50", %Operations.Adjust{method: :hsl, saturation: 0.5}},
            {"e_gamma:-10", %Operations.Adjust{method: :hsl, gamma: 0.9}}
          ] do
        assert {:ok, %Pipeline{operations: [^adjust]}} = Options.parse(options)
      end
    end

    # Measured on res.cloudinary.com, 2026-12-12.
    test "the adjustments have the levels, the limits and the defaults of the live CDN" do
      for {options, same} <- [
            {"e_brightness", "e_brightness:80"},
            {"e_saturation", "e_saturation:80"},
            {"e_contrast", "e_contrast:0"},
            {"e_gamma", "e_gamma:0"},
            {"e_contrast:300", "e_contrast:100"},
            {"e_contrast:-300", "e_contrast:-100"},
            {"e_gamma:151", "e_gamma:150"},
            {"e_gamma:-51", "e_gamma:-50"}
          ] do
        assert {:ok, pipeline} = Options.parse(options)
        assert Options.parse(same) == {:ok, pipeline}
      end

      assert {:ok, %Pipeline{operations: [%Operations.Adjust{brightness: 4.0}]}} =
               Options.parse("e_brightness:300")

      assert {:ok, %Pipeline{operations: [%Operations.Adjust{saturation: -0.5}]}} =
               Options.parse("e_saturation:-150")

      assert {:ok, %Pipeline{operations: [%Operations.Adjust{brightness: brightness}]}} =
               Options.parse("e_brightness:-99")

      assert_in_delta brightness, 0.01, 1.0e-9

      for options <- ["e_brightness:-100", "e_brightness:1.5", "e_contrast:abc", "e_gamma:x"] do
        assert {:error, %Error{tag: :invalid_option}} = Options.parse(options)
      end
    end

    test "b_ colours the corners of an opaque image as well" do
      assert {:ok,
              %Pipeline{
                operations: [
                  %Operations.Rotate{opaque_corners: "#ff0000"},
                  %Operations.Background{}
                ]
              }} =
               Options.parse("b_rgb:ff0000,a_20")

      assert {:ok, %Pipeline{operations: [%Operations.Rotate{opaque_corners: nil}]}} =
               Options.parse("a_20")
    end

    test "e_grayscale is a grey of the luma" do
      assert {:ok, %Pipeline{operations: [%Operations.Adjust{method: :luma, saturation: +0.0}]}} =
               Options.parse("e_grayscale")
    end

    test "b_rgb:RRGGBB emits Background operation with #-prefix" do
      assert {:ok, %Pipeline{operations: [%Operations.Background{color: "#ff0000"}]}} =
               Options.parse("b_rgb:ff0000")
    end

    test "e_replace_color:<to> emits ReplaceColor with :auto source" do
      assert {:ok, %Pipeline{operations: [%Operations.ReplaceColor{} = operation]}} =
               Options.parse("e_replace_color:white")

      assert operation.to == "white"
      assert operation.from == :auto
      assert operation.threshold == 50
      assert operation.method == :shift
    end

    test "e_replace_color:<to>:<tolerance>" do
      assert {:ok,
              %Pipeline{operations: [%Operations.ReplaceColor{to: "white", threshold: 30.0}]}} =
               Options.parse("e_replace_color:white:30")
    end

    test "e_replace_color:<to>:<tolerance>:<from> with hex inputs" do
      assert {:ok,
              %Pipeline{
                operations: [
                  %Operations.ReplaceColor{
                    to: "#ffffff",
                    from: "#ff0000",
                    threshold: 25.0
                  }
                ]
              }} = Options.parse("e_replace_color:ffffff:25:ff0000")
    end

    test "e_replace_color with rgb:RRGGBB source" do
      assert {:ok,
              %Pipeline{
                operations: [%Operations.ReplaceColor{from: "#abcdef"}]
              }} = Options.parse("e_replace_color:white:50:rgb:abcdef")
    end

    # Each is what the live CDN does.
    test "e_replace_color reads its arguments as Cloudinary does" do
      for {value, threshold, from} <- [
            {"white:", 50, :auto},
            {"white:50:", 50, :auto},
            {"white:-5", 0, :auto},
            {"white:12.5", 12.5, :auto},
            {"white:1000:808080", 1000, "#808080"},
            {"white:30:blue:3", 30, "blue"}
          ] do
        assert {:ok, %Pipeline{operations: [operation]}} =
                 Options.parse("e_replace_color:" <> value)

        assert {value, operation.threshold, operation.from} == {value, threshold * 1.0, from}
      end

      for value <- ["", ":50", "white:50:auto"] do
        assert {:error, %Error{}} = Options.parse("e_replace_color:" <> value)
      end
    end

    test "e_replace_color tolerance must be a number" do
      assert {:error, %Error{tag: :invalid_option}} =
               Options.parse("e_replace_color:white:notanumber")
    end
  end

  describe "colorspace" do
    test "cs_srgb emits a Colorspace operation" do
      assert {:ok, %Pipeline{operations: [%Operations.Colorspace{target: :srgb}]}} =
               Options.parse("cs_srgb")
    end

    test "cs_tinysrgb maps to :srgb (Cloudinary's tinification is a product layer, not a colorspace)" do
      assert {:ok, %Pipeline{operations: [%Operations.Colorspace{target: :srgb}]}} =
               Options.parse("cs_tinysrgb")
    end

    test "cs_cmyk emits a Colorspace{target: :cmyk}" do
      assert {:ok, %Pipeline{operations: [%Operations.Colorspace{target: :cmyk}]}} =
               Options.parse("cs_cmyk")
    end
  end

  describe "geometry" do
    test "e_trim takes a tolerance percent and a colour override" do
      for {options, threshold, color} <- [
            {"e_trim", 25, nil},
            {"e_trim:50", 127, nil},
            {"e_trim:0", 0, nil},
            {"e_trim:100", 255, nil},
            {"e_trim:50:yellow", 127, [255, 255, 0]},
            {"e_trim:10:ffffff", 25, [255, 255, 255]},
            {"e_trim:10:white:x", 25, [255, 255, 255]},
            {"e_trim:10:+white", 25, [0, 0, 0]},
            {"e_trim:10:-red", 25, [0, 0, 0]},
            {"e_trim:10:", 25, [0, 0, 0]},
            {"e_trim:10:rgb", 25, [0, 0, 0]},
            {"e_trim:10:rgb:ffffff", 25, [0, 0, 0]},
            {"e_trim:10:hsl", 25, [0, 0, 0]}
          ] do
        assert {:ok,
                %Pipeline{
                  operations: [
                    %Operations.Trim{mode: :border, threshold: ^threshold, color: ^color}
                  ]
                }} =
                 Options.parse(options)
      end

      for options <- [
            "e_trim:101",
            "e_trim:-1",
            "e_trim:x",
            "e_trim:10:bogus",
            "e_trim:10:+",
            "e_trim:10:-",
            "e_trim:10:+5",
            "e_trim:10:+ff0000",
            "e_trim:10:+bogus"
          ] do
        assert {:error, %Error{tag: :invalid_option}} = Options.parse(options)
      end
    end

    test "a_<n> rotates clockwise by any angle, and a dot separates angles to add" do
      for {value, angle} <- [
            {"90", 90},
            {"180", 180},
            {"45", 45},
            {"-45", 315},
            {"405", 45},
            {"90.5", 95},
            {"-10.20", 10},
            {"10.20.30", 60},
            {"10.0", 10},
            {"10.", 10}
          ] do
        assert {:ok, %Pipeline{operations: [%Operations.Rotate{angle: ^angle, zoom: false}]}} =
                 Options.parse("a_" <> value)
      end
    end

    test "b_auto is refused as unsupported" do
      for value <- ["b_auto", "b_auto:border", "b_auto:predominant"] do
        assert {:error, %Error{tag: :unsupported_option}} =
                 Options.parse("w_100,h_100,c_pad," <> value)
      end
    end

    test "a_ignore keeps the pixels as stored, ignoring the EXIF orientation" do
      assert {:ok, %Pipeline{operations: [%Operations.Orientation{value: 1}]}} =
               Options.parse("a_ignore")
    end

    test "a_ with a value that is not a number errors" do
      for value <- ["", "abc", "45deg", "vflip", ".5", ".", "1e2"] do
        assert {:error, %Error{tag: :invalid_option}} = Options.parse("a_" <> value)
      end
    end

    test "a_ in the same stage as the resize, or an earlier one, rotates first" do
      for options <- ["w_300,a_45", "a_45,w_300", "a_45/w_300", "a_45"] do
        assert {:ok, %Pipeline{operations: operations}} = Options.parse(options)

        assert %Operations.Rotate{before_resize: true} =
                 Enum.find(operations, &match?(%Operations.Rotate{}, &1))
      end

      # In a later stage, it runs after the resize of the stage before.
      assert {:ok,
              %Pipeline{
                operations: [
                  %Operations.Resize{width: 300},
                  %Operations.Stage{},
                  %Operations.Rotate{angle: 45}
                ]
              }} =
               Options.parse("w_300/a_45")
    end

    test "each / stage keeps its own operations, in order, carrying only the output settings" do
      assert {:ok, %Pipeline{operations: operations, output: output}} =
               Options.parse("c_crop,w_400,h_400,f_png/e_sharpen/c_scale,w_200,q_60/e_sharpen")

      assert [
               %Operations.Resize{fit: :extract, width: 400, height: 400},
               %Operations.Stage{},
               %Operations.Sharpen{},
               %Operations.Stage{},
               %Operations.Resize{fit: :squeeze, width: 200},
               %Operations.Stage{},
               %Operations.Sharpen{}
             ] = operations

      assert %Operations.Format{type: :png, quality: 60} = output
    end

    test "a stage with nothing to do leaves no boundary" do
      assert {:ok, %Pipeline{operations: [%Operations.Resize{width: 200}]}} =
               Options.parse("fl_progressive/w_200")

      assert {:ok, %Pipeline{operations: [%Operations.Resize{width: 200}]}} =
               Options.parse("w_200/f_png/")
    end

    test "bo_<W>px_solid_<color> emits a uniform Border" do
      assert {:ok,
              %Pipeline{
                operations: [
                  %Operations.Border{color: "#000000", top: 5, right: 5, bottom: 5, left: 5}
                ]
              }} = Options.parse("bo_5px_solid_000000")

      assert {:ok, %Pipeline{operations: [%Operations.Border{color: "#ff0000"}]}} =
               Options.parse("bo_3px_solid_rgb:ff0000")
    end

    test "colours are names, hex digits, or rgb: and hex digits" do
      for {value, color} <- [
            {"red", "red"},
            {"transparent", "transparent"},
            {"f00", "#f00"},
            {"rgb:ff000080", "#ff000080"}
          ] do
        assert {:ok, %Pipeline{operations: [%Operations.Border{color: ^color, order: :last}]}} =
                 Options.parse("bo_3px_solid_" <> value)

        assert {:ok, %Pipeline{operations: [%Operations.Background{color: ^color, order: :last}]}} =
                 Options.parse("b_" <> value)

        assert {:ok, %Pipeline{operations: [%Operations.ReplaceColor{to: ^color, from: ^color}]}} =
                 Options.parse("e_replace_color:#{value}:10:#{value}")
      end
    end

    test "a colour that is not one is an invalid option" do
      for value <- ["notacolour", "rgb:red", "12345"],
          options <- [
            "bo_3px_solid_" <> value,
            "b_" <> value,
            "e_replace_color:#{value}:10:red",
            "e_replace_color:red:10:#{value}"
          ] do
        assert {:error, %Error{tag: :invalid_option}} = Options.parse(options)
      end
    end

    # Each case matches the size of the live CDN's rendering.
    test "a stage is scaled by its own dpr_, and from the last sized one by the delivery's" do
      for {options, dprs, borders} <- [
            {"w_100,bo_10px_solid_red/w_600/dpr_2", [1, 2], [10]},
            {"dpr_2/w_100,bo_10px_solid_red/w_600", [1, 2], [10]},
            {"w_100,bo_10px_solid_red,dpr_2/w_600", [2, 2], [20]},
            {"w_100,bo_10px_solid_red,dpr_2/w_600,dpr_3", [2, 3], [20]},
            {"w_100,bo_10px_solid_red,dpr_2/w_600,dpr_1", [2, 1], [20]},
            {"w_100,dpr_2/bo_10px_solid_red/w_600", [2, 2], [10]},
            {"w_100/bo_10px_solid_red,dpr_2/w_600", [1, 2], [20]},
            {"w_300/w_100/dpr_2", [1, 2], []},
            {"bo_10px_solid_red/dpr_2", [], [20]},
            {"w_100,bo_3px_solid_red,dpr_1.5", [1.5], [5]}
          ] do
        assert {:ok, %Pipeline{operations: operations}} = Options.parse(options)

        assert {options, dprs} ==
                 {options,
                  for(
                    %Operations.Resize{width: width, dpr: dpr} when is_integer(width) <-
                      operations,
                    do: dpr
                  )}

        assert {options, borders} ==
                 {options, for(%Operations.Border{top: top} <- operations, do: top)}
      end
    end

    test "dpr_ scales the resize, border and corners of the last sized stage" do
      for options <- [
            "w_100,bo_10px_solid_red,r_20,dpr_2",
            "w_100,bo_10px_solid_red,r_20/dpr_2",
            "dpr_2/w_100,bo_10px_solid_red,r_20"
          ] do
        assert {:ok, %Pipeline{operations: operations}} = Options.parse(options)

        assert %Operations.Resize{dpr: 2} =
                 Enum.find(operations, &match?(%Operations.Resize{width: 100}, &1))

        assert %Operations.Rounded{radius: 40} =
                 Enum.find(operations, &is_struct(&1, Operations.Rounded))

        assert %Operations.Border{top: 20, left: 20, radius: 40} =
                 Enum.find(operations, &is_struct(&1, Operations.Border))
      end
    end

    test "b_ is filled in last, but only colours the padding of a padded resize" do
      assert {:ok, %Pipeline{operations: operations}} = Options.parse("w_100,c_fill,b_red")

      assert %Operations.Background{order: :last} =
               Enum.find(operations, &is_struct(&1, Operations.Background))

      for fit <- ["pad", "lpad", "mpad"] do
        assert {:ok, %Pipeline{operations: operations}} =
                 Options.parse("w_100,h_100,c_#{fit},b_red")

        assert %Operations.Resize{background: "red"} =
                 Enum.find(operations, &is_struct(&1, Operations.Resize))

        assert %Operations.Background{order: :before_effects} =
                 Enum.find(operations, &is_struct(&1, Operations.Background))
      end
    end

    test "a translucent b_ loses its opacity in a JPEG, but for a padded resize" do
      assert {:ok, %Pipeline{operations: [%Operations.Background{jpeg: :drop_opacity}]}} =
               Options.parse("b_rgb:ff000080")

      assert {:ok, %Pipeline{operations: operations}} =
               Options.parse("w_9,h_9,c_pad,b_rgb:ff000080")

      assert %Operations.Background{jpeg: :blend} =
               Enum.find(operations, &is_struct(&1, Operations.Background))
    end

    test "a border is drawn on a canvas of b_, finished as b_ is" do
      assert {:ok, %Pipeline{operations: operations}} =
               Options.parse("bo_9px_solid_rgb:00ff0080,b_rgb:ff000080")

      assert %Operations.Border{
               color: "#00ff0080",
               background: %Operations.Background{color: "#ff000080", jpeg: :drop_opacity}
             } = Enum.find(operations, &is_struct(&1, Operations.Border))

      assert {:ok, %Pipeline{operations: operations}} =
               Options.parse("bo_9px_solid_blue,b_rgb:ff000080,w_9,h_9,c_pad")

      assert %Operations.Border{background: %Operations.Background{jpeg: :blend}} =
               Enum.find(operations, &is_struct(&1, Operations.Border))

      assert {:ok, %Pipeline{operations: [%Operations.Border{background: nil}]}} =
               Options.parse("bo_9px_solid_blue")
    end

    # A transparent 20x10 source, rendered as on the live CDN (2026-12-13): a
    # translucent b_ is there twice under the image and its padding, and once
    # under the border.
    test "a translucent b_ with bo_ fills the image twice" do
      source = Image.new!(20, 10, color: [0, 0, 0, 0])

      for {options, point, expected} <- [
            {"bo_2px_solid_blue,b_rgb:ff000080", {10, 5}, [255, 0, 0, 191]},
            {"bo_2px_solid_blue,b_rgb:ff000040", {10, 5}, [255, 0, 0, 112]},
            {"bo_2px_solid_blue,b_rgb:ff000080", {0, 0}, [0, 0, 255, 255]},
            {"bo_2px_solid_rgb:0000ff80,b_rgb:ff000080", {0, 0}, [109, 0, 146, 223]},
            {"bo_2px_solid_blue,b_rgb:ff000080,w_20,h_20,c_pad", {10, 4}, [255, 0, 0, 191]},
            {"bo_2px_solid_rgb:0000ff80,b_rgb:ff000080,w_20,h_20,c_pad", {0, 0},
             [85, 0, 170, 191]},
            {"b_rgb:ff000080", {10, 5}, [255, 0, 0, 128]}
          ] do
        {:ok, pipeline} = Options.parse(options)
        {:ok, pipeline} = Normaliser.normalise(pipeline)
        {:ok, image} = Interpreter.execute(pipeline, source, output_format: :png)
        {x, y} = point

        assert_in_delta_list(Image.get_pixel!(image, x, y), expected, 1, options)
      end
    end

    test "fl_force_strip etc. are silently accepted" do
      assert {:ok, %Pipeline{operations: []}} = Options.parse("fl_force_strip")
      assert {:ok, %Pipeline{operations: []}} = Options.parse("fl_progressive")
    end

    test "a source keeps its colour profile, unless fl_strip_profile" do
      assert {:ok, %Pipeline{output: %{color_profile: :keep}}} = Options.parse("w_100")

      assert {:ok, %Pipeline{output: %{color_profile: :srgb}}} =
               Options.parse("w_100,fl_strip_profile")
    end
  end

  describe "overlays" do
    test "l_<public-id> emits a single-Layer Draw operation" do
      assert {:ok, %Pipeline{operations: [%Operations.Draw{layers: [layer]}]}} =
               Options.parse("l_watermarks:logo.png")

      assert layer.source.kind == :path
      # `:` is replaced with `:` literally - we don't transform it.
      assert layer.source.ref =~ "watermarks"
    end
  end

  # Measured on res.cloudinary.com, 2026-12-12.
  describe "repeated parameters" do
    test "the last of a component applies, and e_ is one parameter" do
      for {repeated, last} <- [
            {"e_sepia,e_blur:400", "e_blur:400"},
            {"e_blur:400,e_sepia", "e_sepia"},
            {"e_brightness:50,e_contrast:50", "e_contrast:50"},
            {"e_trim,e_sepia", "e_sepia"},
            {"e_blur:400,a_90,e_sepia", "a_90,e_sepia"},
            {"w_200,w_100", "w_100"},
            {"a_10,a_90", "a_90"},
            {"r_10,r_60", "r_60"},
            {"o_30,o_80", "o_80"},
            {"q_10,q_90", "q_90"},
            {"bo_5px_solid_red,bo_10px_solid_blue", "bo_10px_solid_blue"},
            {"w_200,h_200,c_fill,c_pad", "w_200,h_200,c_pad"},
            {"w_200,h_300,c_pad,b_red,b_blue", "w_200,h_300,c_pad,b_blue"},
            {"l_woman,l_sample,w_100", "l_sample,w_100"}
          ] do
        assert {repeated, Options.parse(repeated)} == {repeated, Options.parse(last)}
      end
    end

    test "a value that is replaced is not checked" do
      for {repeated, last} <- [
            {"e_bogus,e_sepia", "e_sepia"},
            {"e_blur:abc,e_sepia", "e_sepia"},
            {"w_0,w_100", "w_100"},
            {"a_hflip,a_90", "a_90"},
            {"r_abc,r_20", "r_20"}
          ] do
        assert {:ok, pipeline} = Options.parse(repeated)
        assert {:ok, ^pipeline} = Options.parse(last)
      end

      assert {:error, %Error{tag: :unknown_option}} = Options.parse("e_sepia,e_bogus")
    end

    test "a JPEG is progressive above 13,000 pixels, or as fl_progressive says" do
      assert {:ok, %Pipeline{output: %Operations.Format{progressive: {:above_pixels, 13_000}}}} =
               Options.parse("w_200")

      for {flag, progressive} <- [
            {"fl_progressive", true},
            {"fl_progressive:semi", true},
            {"fl_progressive:steep", true},
            {"fl_progressive:none", false}
          ] do
        assert {:ok, %Pipeline{output: %Operations.Format{progressive: ^progressive}}} =
                 Options.parse("f_jpg,#{flag}")
      end

      assert {:error, %Error{tag: :invalid_option}} = Options.parse("fl_progressive:bogus")

      for {options, progressive} <- [
            {"w_600,q_80", false},
            {"w_600,q_0", false},
            {"w_600,q_0.5", false},
            {"w_600,q_auto", {:above_pixels, 13_000}},
            {"w_600,q_80,fl_progressive", true},
            {"w_600,fl_progressive,q_80", true},
            {"w_600,q_80,fl_progressive:none", false}
          ] do
        assert {^options, {:ok, %Pipeline{output: %Operations.Format{progressive: ^progressive}}}} =
                 {options, Options.parse(options)}
      end
    end

    test "flags add up, and each is checked" do
      {:ok, progressive} = Options.parse("f_jpg,fl_progressive")
      {:ok, lossy} = Options.parse("f_jpg,fl_lossy")

      for options <- ["f_jpg,fl_progressive,fl_lossy", "f_jpg,fl_lossy,fl_progressive"] do
        {:ok, both} = Options.parse(options)
        refute both == progressive
        refute both == lossy
      end

      for options <- ["fl_bogus,fl_lossy", "fl_lossy,fl_bogus"] do
        assert {:error, %Error{tag: :invalid_option}} = Options.parse(options)
      end
    end

    test "effects in components of their own all apply, in order" do
      assert {:ok,
              %Pipeline{
                operations: [%Operations.Blur{}, %Operations.Stage{}, %Operations.Sepia{}]
              }} =
               Options.parse("e_blur:400/e_sepia")
    end
  end

  describe "e_cartoonify" do
    # Each pair rendered identical pixels on the live CDN, 2026-12-13.
    @cartoons [
      {"e_cartoonify", 50, 40},
      {"e_cartoonify:50", 50, 40},
      {"e_cartoonify:50:", 50, 40},
      {"e_cartoonify:50::", 50, 40},
      {"e_cartoonify::", 50, 40},
      {"e_cartoonify:25", 25, 20},
      {"e_cartoonify:33", 33, 26},
      {"e_cartoonify:0", 0, 0},
      {"e_cartoonify:100", 100, 80},
      {"e_cartoonify:300", 100, 80},
      {"e_cartoonify:2.5", 2, 1},
      {"e_cartoonify:7x", 7, 5},
      {"e_cartoonify:abc", 0, 0},
      {"e_cartoonify:-1", 0, 0},
      {"e_cartoonify:0050:40", 50, 40},
      {"e_cartoonify::50", 50, 50},
      {"e_cartoonify:50:0", 50, 0},
      {"e_cartoonify:50:50.5", 50, 50},
      {"e_cartoonify:50:101", 50, 100},
      {"e_cartoonify:50:+5", 50, 5},
      {"e_cartoonify:50:abc", 50, 0},
      {"e_cartoonify:50:BW", 50, 0},
      {"e_cartoonify:50:-5", 50, 0},
      {"e_cartoonify:::bw", 50, 0},
      {"e_cartoonify:50:80:3", 50, 80},
      {"e_cartoonify:50:bw", 50, :bw},
      {"e_cartoonify::bw", 50, :bw},
      {"e_cartoonify:50:bw:9", 50, :bw},
      {"e_cartoonify:#{String.duplicate("9", 40)}", 100, 80}
    ]

    test "is read as the live CDN reads it, and never refused" do
      for {url, line_strength, color_reduction} <- @cartoons do
        assert {:ok, %Pipeline{operations: [cartoon]}} = Options.parse(url)

        assert {url, cartoon} ==
                 {url,
                  %Operations.Cartoonify{
                    line_strength: line_strength,
                    color_reduction: color_reduction
                  }}
      end
    end
  end

  describe "e_sepia" do
    test "is 80 without a value and takes any integer" do
      for {effect, strength} <- [
            {"e_sepia", 0.8},
            {"e_sepia:50", 0.5},
            {"e_sepia:080", 0.8},
            {"e_sepia:0", 0.0},
            {"e_sepia:200", 2.0},
            {"e_sepia:-50", -0.5}
          ] do
        assert {:ok,
                %Pipeline{
                  operations: [%Operations.Sepia{method: :threshold, strength: ^strength}]
                }} =
                 Options.parse(effect)
      end
    end

    test "refuses what the live CDN refuses" do
      for effect <- ["e_sepia:abc", "e_sepia:33.5", "e_sepia:+50", "e_sepia:50:50"] do
        assert {:error, %Error{tag: :invalid_option}} = Options.parse(effect)
      end
    end
  end

  describe "unsupported / unknown" do
    # A video effect, which changes nothing in a still image on the live CDN.
    test "e_fade takes a whole number of either sign and changes nothing" do
      for options <- ["e_fade", "e_fade:", "e_fade:500", "e_fade:-500", "e_fade:-100000"] do
        assert {^options, {:ok, %Pipeline{operations: []}}} = {options, Options.parse(options)}
      end

      for options <- ["e_fade:abc", "e_fade:0.5", "e_fade:5:6", "e_fade:-"] do
        assert {:error, %Error{tag: :invalid_option}} = Options.parse(options)
      end
    end

    test "e_vignette emits a Vignette operation" do
      assert {:ok, %Pipeline{operations: [%Operations.Vignette{strength: 0.2}]}} =
               Options.parse("e_vignette")
    end

    test "e_vignette outside 0..100 is the nearest end of it, and not a number is an error" do
      for {value, strength} <- [{"101", 1.0}, {"-5", 0.0}, {"0", 0.0}] do
        assert {:ok, %Pipeline{operations: [%Operations.Vignette{strength: parsed}]}} =
                 Options.parse("e_vignette:" <> value)

        assert parsed == strength
      end

      assert {:error, %Error{tag: :invalid_option}} = Options.parse("e_vignette:abc")
    end

    test "e_vignette:30 emits a Vignette operation with the parsed strength" do
      assert {:ok, %Pipeline{operations: [%Operations.Vignette{strength: 0.3}]}} =
               Options.parse("e_vignette:30")
    end

    test "e_improve emits an Enhance operation" do
      assert {:ok, %Pipeline{operations: [%Operations.Enhance{}]}} = Options.parse("e_improve")
    end

    test "cs_<unsupported> returns :unsupported_option" do
      assert {:error, %Error{tag: :unsupported_option}} = Options.parse("cs_adobergb")
    end

    test "t_<name> returns :unsupported_option" do
      assert {:error, %Error{tag: :unsupported_option}} = Options.parse("t_my_named")
    end

    test "unknown key strict=true returns :unknown_option" do
      assert {:error, %Error{tag: :unknown_option}} = Options.parse("notarealkey_1")
    end

    test "unknown key strict=false ignored" do
      assert {:ok, %Pipeline{operations: []}} = Options.parse("notarealkey_1", strict?: false)
    end
  end

  describe "round-trip canonical ordering" do
    test "rotate -> resize -> background -> border -> effect" do
      for {effect, operation} <- [
            {"e_brightness:10", Operations.Adjust},
            {"e_sharpen:20", Operations.Sharpen},
            {"e_blur:200", Operations.Blur}
          ] do
        {:ok, pipeline} =
          Options.parse("#{effect},bo_2px_solid_fff,b_rgb:000,w_200,c_fill,a_90")

        kinds = Enum.map(pipeline.operations, & &1.__struct__)

        assert kinds == [
                 Operations.Rotate,
                 Operations.Resize,
                 Operations.Background,
                 Operations.Border,
                 operation
               ]
      end
    end
  end

  describe "pg_" do
    # Each value picked the same frame on the live CDN, 2026-12-13.
    @frames [
      {"pg_1", 1},
      {"pg_2", 2},
      {"pg_02", 2},
      {"pg_2.", 2},
      {"pg_2.9", 2},
      {"pg_0", 0},
      {"pg_-0", 0},
      {"pg_-1", -1},
      {"pg_200", 200}
    ]

    test "picks a frame by number" do
      for {options, frame} <- @frames do
        assert {:ok, %Pipeline{output: %Operations.Format{frame: ^frame}}} =
                 Options.parse(options),
               options
      end
    end

    test "refuses a number Cloudinary refuses" do
      for options <- ["pg_+2", "pg_.5", "pg_1e1", "pg_abc", "pg_2abc"] do
        assert {:error, %Error{tag: :invalid_option}} = Options.parse(options), options
      end
    end

    test "leaves the frame unset without it" do
      assert {:ok, %Pipeline{output: %Operations.Format{frame: nil}}} = Options.parse("w_100")
    end
  end

  defp assert_in_delta_list(actual, expected, delta, message) do
    assert length(actual) == length(expected), message

    for {a, e} <- Enum.zip(actual, expected) do
      assert_in_delta a, e, delta, message
    end
  end
end
