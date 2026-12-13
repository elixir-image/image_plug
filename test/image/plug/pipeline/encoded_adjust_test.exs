defmodule Image.Plug.Pipeline.EncodedAdjustTest do
  use ExUnit.Case, async: true

  alias Image.Plug.Pipeline.EncodedAdjust
  alias Image.Plug.Pipeline.Operations

  doctest EncodedAdjust

  # What Cloudflare makes of one colour, measured on
  # developers.cloudflare.com, 2026-12-12.
  @saturations [
    {0.0, [243, 89, 59], [141, 141, 141]},
    {0.0, [4, 34, 119], [44, 44, 44]},
    {0.5, [243, 89, 59], [200, 118, 110]},
    {0.5, [2, 67, 184], [55, 72, 144]},
    {1.05, [246, 130, 31], [247, 129, 25]},
    {1.2, [204, 156, 185], [213, 150, 189]},
    {1.5, [113, 110, 138], [113, 106, 159]},
    {1.5, [125, 49, 133], [137, 15, 149]},
    {2.0, [92, 82, 160], [96, 47, 219]},
    {2.0, [126, 49, 133], [139, 4, 151]},
    {2.0, [245, 222, 203], [254, 218, 189]},
    {3.0, [97, 94, 126], [107, 0, 244]},
    {3.0, [118, 110, 175], [123, 73, 255]},
    {3.0, [177, 128, 164], [244, 0, 210]}
  ]

  defp adjusted(color, strengths) do
    {:ok, image} =
      Image.new!(2, 2, color: color)
      |> adjust(strengths)

    Image.get_pixel!(image, 0, 0)
  end

  defp adjust(image, strengths) do
    EncodedAdjust.apply(image, struct!(%Operations.Adjust{method: :encoded}, strengths))
  end

  defp assert_close(actual, expected, tolerance) do
    for {channel, wanted} <- Enum.zip(actual, expected) do
      assert_in_delta channel, wanted, tolerance, "#{inspect(actual)} is not #{inspect(expected)}"
    end
  end

  describe "brightness, contrast and gamma" do
    test "are sums on the stored values" do
      assert adjusted([10, 100, 200], brightness: 1.5) == [15, 150, 255]
      assert adjusted([10, 100, 200], contrast: 1.5) == [0, 86, 236]
      assert adjusted([10, 100, 200], gamma: 2.0) == [50, 160, 226]
      assert adjusted([10, 100, 200], gamma: 0.5) == [0, 39, 157]
    end

    test "round a half down" do
      assert adjusted([1, 3, 5], brightness: 0.5) == [0, 1, 2]
    end

    test "are applied as gamma, brightness, contrast, with no clipping between the last two" do
      assert adjusted([200, 200, 200], brightness: 1.5, contrast: 0.6) == [231, 231, 231]
      assert adjusted([64, 64, 64], brightness: 0.5, gamma: 2.0) == [64, 64, 64]
      assert adjusted([64, 64, 64], contrast: 0.5, gamma: 2.0) == [128, 128, 128]
    end

    test "take the smallest and the largest strengths" do
      assert adjusted([10, 100, 200], brightness: 0.0) == [0, 0, 0]
      assert adjusted([10, 100, 200], contrast: 0.0) == [127, 127, 127]
      assert adjusted([10, 100, 200], contrast: 255.0) == [0, 0, 255]

      for gamma <- [0.0, 1.0e-320, 0.001] do
        assert adjusted([10, 100, 255], gamma: gamma) == [0, 0, 255]
      end

      assert adjusted([0, 100, 255], gamma: 255.0) == [0, 254, 255]
    end
  end

  describe "saturation" do
    test "gives the colours that Cloudflare gives" do
      for {saturation, color, expected} <- @saturations do
        assert_close(adjusted(color, saturation: saturation), expected, 3)
      end
    end

    test "keeps the greys grey" do
      for grey <- [0, 1, 64, 128, 200, 255], saturation <- [0.0, 0.5, 1.5, 3.0, 255.0] do
        assert adjusted([grey, grey, grey], saturation: saturation) == [grey, grey, grey]
      end
    end

    test "keeps the colours that are already the most colourful" do
      for color <- [[255, 0, 0], [0, 255, 0], [0, 0, 255], [255, 255, 0], [0, 255, 255]],
          saturation <- [1.1, 2.0, 3.0, 255.0] do
        assert_close(adjusted(color, saturation: saturation), color, 5)
      end
    end
  end

  describe "images that are not opaque sRGB" do
    test "keep their transparency" do
      assert adjusted([10, 100, 200, 77], brightness: 1.5, saturation: 1.0) == [15, 150, 255, 77]
      assert [_red, _green, _blue, 77] = adjusted([10, 100, 200, 77], saturation: 2.0)
    end

    test "are adjusted when they are grey" do
      {:ok, grey} =
        Image.new!(2, 2, color: [100, 100, 100])
        |> Image.to_colorspace(:bw)

      for strengths <- [[brightness: 1.5], [brightness: 1.5, saturation: 2.0]] do
        assert {:ok, adjusted} = adjust(grey, strengths)
        assert Image.bands(adjusted) == 1
        assert_close(Image.get_pixel!(adjusted, 0, 0), [150], 1)
      end
    end
  end
end
