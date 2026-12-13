defmodule Image.Plug.Provider.IIIF.OptionsTest do
  @moduledoc """
  Tests for `Image.Plug.Provider.IIIF.Options.parse/2` — the
  segment-decoder. Walks through every accepted form for region /
  size / rotation / quality / format and confirms each lands in
  the right IR operation.
  """

  use ExUnit.Case, async: true

  alias Image.Plug.Provider.IIIF.Options

  doctest Options
  alias Image.Plug.Pipeline
  alias Image.Plug.Pipeline.Operations

  defp parse(region, size, rotation, qf) do
    Options.parse({region, size, rotation, qf})
  end

  describe "region" do
    test "full → no Crop operation" do
      assert {:ok, %Pipeline{operations: operations}} = parse("full", "max", "0", "default.jpg")
      refute Enum.find(operations, &match?(%Operations.Crop{}, &1))
    end

    test "x,y,w,h → pixel Crop" do
      assert {:ok, %Pipeline{operations: operations}} =
               parse("100,50,400,300", "max", "0", "default.jpg")

      assert %Operations.Crop{x: 100, y: 50, width: 400, height: 300, units: :pixels} =
               Enum.find(operations, &match?(%Operations.Crop{}, &1))
    end

    test "pct:x,y,w,h → percent Crop" do
      assert {:ok, %Pipeline{operations: operations}} =
               parse("pct:25,25,50,50", "max", "0", "default.jpg")

      assert %Operations.Crop{units: :percent, x: 25.0, y: 25.0, width: 50.0, height: 50.0} =
               Enum.find(operations, &match?(%Operations.Crop{}, &1))
    end

    test "square → a Crop of the largest centred square" do
      assert {:ok, %Pipeline{operations: operations}} = parse("square", "max", "0", "default.jpg")

      assert %Operations.Crop{units: :square} =
               Enum.find(operations, &match?(%Operations.Crop{}, &1))
    end

    test "only non-negative integers in pixels and decimal digits in percentages" do
      for region <-
            ["-5,0,10,10", "1e2,0,10,10", "0,0,10.5,10", "+5,0,10,10", "0,0,0,10"] ++
              ["pct:-1,0,10,10", "pct:1e1,0,10,10", "pct:.5,0,10,10", "pct:0,0,0,10"] ++
              ["0,0,10", "0,0,10,10,10", "0, 0,10,10"] do
        assert {^region, {:error, %{tag: :malformed_url}}} =
                 {region, parse(region, "max", "0", "default.jpg")}
      end
    end

    test "garbage region → malformed_url" do
      assert {:error, %{tag: :malformed_url}} = parse("not,a,region", "max", "0", "default.jpg")
    end
  end

  describe "size" do
    test "max → the largest size, not beyond the region" do
      assert {:ok, %Pipeline{operations: operations}} = parse("full", "max", "0", "default.jpg")

      assert %Operations.Resize{largest?: true, upscale?: false, width: nil, height: nil} =
               Enum.find(operations, &match?(%Operations.Resize{}, &1))
    end

    test "^max → the largest size the server allows" do
      assert {:ok, %Pipeline{operations: operations}} = parse("full", "^max", "0", "default.jpg")

      assert %Operations.Resize{largest?: true, upscale?: true} =
               Enum.find(operations, &match?(%Operations.Resize{}, &1))
    end

    test "w, → width-only Resize" do
      assert {:ok, %Pipeline{operations: operations}} = parse("full", "600,", "0", "default.jpg")

      assert %Operations.Resize{width: 600, height: nil, upscale?: false} =
               Enum.find(operations, &match?(%Operations.Resize{}, &1))
    end

    test ",h → height-only Resize" do
      assert {:ok, %Pipeline{operations: operations}} = parse("full", ",400", "0", "default.jpg")

      assert %Operations.Resize{width: nil, height: 400} =
               Enum.find(operations, &match?(%Operations.Resize{}, &1))
    end

    test "w,h → squeeze fit" do
      assert {:ok, %Pipeline{operations: operations}} =
               parse("full", "600,400", "0", "default.jpg")

      assert %Operations.Resize{width: 600, height: 400, fit: :squeeze} =
               Enum.find(operations, &match?(%Operations.Resize{}, &1))
    end

    test "!w,h → contain fit" do
      assert {:ok, %Pipeline{operations: operations}} =
               parse("full", "!600,400", "0", "default.jpg")

      assert %Operations.Resize{width: 600, height: 400, fit: :contain} =
               Enum.find(operations, &match?(%Operations.Resize{}, &1))
    end

    test "^!w,h → contain fit + upscale" do
      assert {:ok, %Pipeline{operations: operations}} =
               parse("full", "^!600,400", "0", "default.jpg")

      assert %Operations.Resize{width: 600, height: 400, fit: :contain, upscale?: true} =
               Enum.find(operations, &match?(%Operations.Resize{}, &1))
    end

    test "pct:N → size_pct" do
      assert {:ok, %Pipeline{operations: operations}} =
               parse("full", "pct:50", "0", "default.jpg")

      assert %Operations.Resize{size_pct: 50.0, upscale?: false, width: nil, height: nil} =
               Enum.find(operations, &match?(%Operations.Resize{}, &1))
    end

    test "pct:N over 100 without ^ → malformed_url" do
      assert {:error, %{tag: :malformed_url}} = parse("full", "pct:150", "0", "default.jpg")
    end

    test "^pct:N over 100 → size_pct with upscale" do
      assert {:ok, %Pipeline{operations: operations}} =
               parse("full", "^pct:150", "0", "default.jpg")

      assert %Operations.Resize{size_pct: 150.0, upscale?: true} =
               Enum.find(operations, &match?(%Operations.Resize{}, &1))
    end

    test "garbage size → malformed_url" do
      assert {:error, %{tag: :malformed_url}} = parse("full", "junk", "0", "default.jpg")
    end

    for size <- [",0", ",x", "0,", "x,", "10,x", "x,10", "0,10", "!10", "!10,x", "!x,10", "^!0,5"] do
      test "malformed size #{inspect(size)} names the whole size segment" do
        assert {:error, %{tag: :malformed_url, details: %{segment: "size", value: value}}} =
                 parse("full", unquote(size), "0", "default.jpg")

        assert value == String.trim_leading(unquote(size), "^")
      end
    end
  end

  describe "rotation" do
    test "0 → no Rotate operation" do
      assert {:ok, %Pipeline{operations: operations}} = parse("full", "max", "0", "default.jpg")
      refute Enum.find(operations, &match?(%Operations.Rotate{}, &1))
    end

    test "90 → integer Rotate" do
      assert {:ok, %Pipeline{operations: operations}} = parse("full", "max", "90", "default.jpg")

      assert %Operations.Rotate{angle: 90} =
               Enum.find(operations, &match?(%Operations.Rotate{}, &1))
    end

    test "45.5 → float Rotate" do
      assert {:ok, %Pipeline{operations: operations}} =
               parse("full", "max", "45.5", "default.jpg")

      assert %Operations.Rotate{angle: 45.5} =
               Enum.find(operations, &match?(%Operations.Rotate{}, &1))
    end

    test "!N mirrors and then rotates: a rotation of 360 - N, then a horizontal flip" do
      orientation_operations = fn rotation ->
        {:ok, %Pipeline{operations: operations}} = parse("full", "max", rotation, "default.jpg")

        Enum.filter(
          operations,
          &(match?(%Operations.Rotate{}, &1) or match?(%Operations.Flip{}, &1))
        )
      end

      assert [%Operations.Rotate{angle: 270}, %Operations.Flip{direction: :horizontal}] =
               orientation_operations.("!90")

      assert [%Operations.Flip{direction: :horizontal}] = orientation_operations.("!0")

      assert [%Operations.Rotate{angle: 337.5}, %Operations.Flip{}] =
               orientation_operations.("!22.5")

      assert {:error, %{tag: :malformed_url}} = parse("full", "max", "!!90", "default.jpg")
    end

    test "!90 renders as a mirror followed by a quarter turn clockwise" do
      # Left half red, right half blue, 40×20.
      image = Image.new!(40, 20, color: :red)
      image = Image.Draw.rect!(image, 20, 0, 20, 20, color: :blue)

      {:ok, parsed} = parse("full", "max", "!90", "default.png")
      {:ok, pipeline} = Image.Plug.Pipeline.Normaliser.normalise(parsed)
      {:ok, rendered} = Image.Plug.Pipeline.Interpreter.execute(pipeline, image)

      {:ok, expected} = Image.flip(image, :horizontal)
      {:ok, expected} = Image.rotate(expected, 90)

      assert {Image.width(rendered), Image.height(rendered)} == {20, 40}

      assert {:ok, +0.0} =
               Image.compare(rendered, expected)
               |> then(fn {:ok, m, _} -> {:ok, m} end)
    end

    test "out-of-range angle → malformed_url" do
      assert {:error, %{tag: :malformed_url}} = parse("full", "max", "999", "default.jpg")
    end
  end

  describe "quality" do
    test "default → no quality operation" do
      assert {:ok, %Pipeline{operations: operations}} = parse("full", "max", "0", "default.jpg")
      refute Enum.find(operations, &match?(%Operations.Adjust{}, &1))
      refute Enum.find(operations, &match?(%Operations.Posterize{}, &1))
    end

    test "color → no quality operation (synonym of default)" do
      assert {:ok, %Pipeline{operations: operations}} = parse("full", "max", "0", "color.jpg")
      refute Enum.find(operations, &match?(%Operations.Adjust{}, &1))
    end

    test "gray → Adjust{saturation: 0.0}" do
      assert {:ok, %Pipeline{operations: operations}} = parse("full", "max", "0", "gray.jpg")

      assert %Operations.Adjust{saturation: s} =
               Enum.find(operations, &match?(%Operations.Adjust{}, &1))

      assert s == 0.0
    end

    test "bitonal → Threshold at 128" do
      assert {:ok, %Pipeline{operations: operations}} = parse("full", "max", "0", "bitonal.png")

      assert %Operations.Threshold{level: 128} =
               Enum.find(operations, &match?(%Operations.Threshold{}, &1))
    end
  end

  describe "format" do
    test ".jpg → :jpeg" do
      assert {:ok, %Pipeline{output: out}} = parse("full", "max", "0", "default.jpg")
      assert out.type == :jpeg
    end

    test ".png → :png" do
      assert {:ok, %Pipeline{output: out}} = parse("full", "max", "0", "default.png")
      assert out.type == :png
    end

    test ".webp → :webp" do
      assert {:ok, %Pipeline{output: out}} = parse("full", "max", "0", "default.webp")
      assert out.type == :webp
    end

    test ".tif → :tiff" do
      assert {:ok, %Pipeline{output: out}} = parse("full", "max", "0", "default.tif")
      assert out.type == :tiff
    end

    test "a format is taken only when this libvips writes it" do
      for {format, type, writes?} <- [
            {"jp2", :jp2, Image.Plug.Capabilities.jp2_write?()},
            {"avif", :avif, Image.Plug.Capabilities.avif_write?()},
            {"gif", :gif, Image.Plug.Capabilities.gif_write?()},
            {"pdf", :pdf, false}
          ] do
        result = parse("full", "max", "0", "default." <> format)

        if writes? do
          assert {^format, {:ok, %Pipeline{output: %{type: ^type}}}} = {format, result}
        else
          assert {^format, {:error, %{tag: :malformed_url}}} = {format, result}
        end
      end
    end

    test ".bmp (unsupported) → malformed_url" do
      assert {:error, %{tag: :malformed_url}} = parse("full", "max", "0", "default.bmp")
    end
  end

  describe "animation" do
    test "every format serves a still image" do
      for qf <- ["default.gif", "default.webp", "default.png", "default.jpg"] do
        assert {:ok, %Pipeline{output: %Operations.Format{anim?: false}}} =
                 parse("full", "max", "0", qf),
               qf
      end
    end
  end
end
