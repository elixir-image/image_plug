defmodule Image.Plug.Pipeline.DisplayP3AdjustTest do
  use ExUnit.Case, async: true

  alias Image.Plug.Pipeline.DisplayP3Adjust
  alias Image.Plug.Pipeline.Operations

  doctest DisplayP3Adjust

  # What imgix makes of one colour, measured on assets.imgix.net, 2026-12-12.
  @live [
    {[brightness: 1.2], [107, 80, 49], [158, 131, 101]},
    {[brightness: 1.2], [137, 174, 211], [188, 225, 255]},
    {[contrast: 1.2], [111, 68, 53], [107, 56, 37]},
    {[contrast: 1.2], [135, 170, 210], [136, 178, 226]},
    {[contrast: 0.4], [121, 88, 49], [125, 112, 97]},
    {[contrast: 0.4], [179, 217, 237], [148, 163, 171]},
    {[gamma: 1.2], [159, 67, 59], [133, 38, 31]},
    {[gamma: 1.2], [179, 217, 237], [158, 205, 231]},
    {[gamma: 0.8], [94, 77, 49], [128, 112, 84]},
    {[gamma: 0.8], [130, 74, 54], [160, 110, 89]},
    {[saturation: 1.6], [94, 77, 49], [103, 76, 29]},
    {[saturation: 1.6], [168, 201, 229], [150, 204, 248]},
    {[saturation: 0.0], [179, 217, 237], [211, 211, 211]},
    {[saturation: 0.0], [94, 77, 49], [79, 79, 79]},
    {[brightness: 1.2, contrast: 1.3, gamma: 0.7, saturation: 1.4], [137, 174, 211],
     [242, 255, 255]}
  ]

  # Pixels of examples/pione.jpg and what imgix makes of them, measured on
  # assets.imgix.net, 2026-12-13.
  @source [[61, 67, 67], [129, 115, 120], [37, 32, 29], [155, 154, 163], [97, 116, 124]]

  @toned [
    {[sepia: 1.0], [[96, 57, 0], [146, 108, 41], [60, 25, 0], [178, 146, 84], [142, 103, 36]]},
    {[sepia: 0.5], [[81, 62, 46], [138, 112, 91], [50, 29, 16], [167, 150, 131], [122, 110, 93]]},
    {[tint: [51, 102, 153]],
     [[17, 40, 59], [37, 76, 107], [5, 18, 29], [52, 100, 140], [35, 72, 102]]},
    {[tint: [255, 0, 0]], [[94, 7, 0], [165, 20, 0], [49, 2, 0], [214, 30, 0], [158, 19, 0]]},
    {[tint: [255, 0, 0], tint_strength: 128 / 255],
     [[80, 48, 47], [148, 84, 86], [44, 21, 18], [188, 114, 118], [132, 85, 89]]}
  ]

  defp adjusted(color, strengths) do
    {:ok, image} =
      2
      |> Image.new!(2, color: color)
      |> adjust(strengths)

    Image.get_pixel!(image, 0, 0)
  end

  defp adjust(image, strengths) do
    {tones, strengths} = Keyword.split(strengths, [:sepia, :tint, :tint_strength])
    adjust = struct!(%Operations.Adjust{method: :display_p3}, strengths)
    DisplayP3Adjust.apply(image, with_tones(adjust, tones))
  end

  defp with_tones(adjust, tones) do
    tint = Keyword.get(tones, :tint)
    sepia = Keyword.get(tones, :sepia)
    strength = Keyword.get(tones, :tint_strength, 1.0)

    %{
      adjust
      | tint: tint && %Operations.Tint{method: :display_p3, color: tint, strength: strength},
        sepia: sepia && %Operations.Sepia{method: :display_p3, strength: sepia}
    }
  end

  defp assert_close(actual, expected, tolerance) do
    for {channel, wanted} <- Enum.zip(actual, expected) do
      assert_in_delta channel, wanted, tolerance, "#{inspect(actual)} is not #{inspect(expected)}"
    end
  end

  test "gives the colours that imgix gives" do
    for {strengths, color, expected} <- @live do
      assert_close(adjusted(color, strengths), expected, 1)
    end
  end

  test "changes no colour when every strength is 1.0" do
    for color <- [[0, 0, 0], [255, 255, 255], [10, 100, 200], [255, 0, 0]] do
      assert_close(adjusted(color, []), color, 1)
    end
  end

  test "applies gamma, then contrast, then brightness, and clips between the last two" do
    assert_close(adjusted([0, 0, 0], contrast: 1.6, brightness: 1.2), [51, 51, 51], 1)
    assert_close(adjusted([255, 255, 255], contrast: 1.6, brightness: 0.8), [204, 204, 204], 1)
    assert_close(adjusted([128, 128, 128], gamma: 0.0, brightness: 0.8), [204, 204, 204], 1)
  end

  test "takes strengths of 0.0, below it and far above 1.0" do
    assert adjusted([10, 100, 200], brightness: 0.0) == [0, 0, 0]
    assert adjusted([10, 100, 200], brightness: 1.0e7) == [255, 255, 255]
    assert adjusted([10, 100, 200], contrast: 0.0) == [127, 127, 127]
    assert adjusted([200, 200, 200], contrast: -1.0) == [54, 54, 54]
    assert adjusted([200, 200, 200], contrast: 1.0e7) == [255, 255, 255]
    assert adjusted([200, 200, 200], gamma: 0.0) == [255, 255, 255]
    assert adjusted([0, 0, 0], gamma: 0.0) == [0, 0, 0]
    assert adjusted([200, 200, 200], gamma: -1.0) == [0, 0, 0]
    assert adjusted([200, 200, 200], gamma: 1.0e7) == [0, 0, 0]
    assert adjusted([255, 255, 255], gamma: 1.0e7) == [255, 255, 255]
  end

  test "keeps the transparency" do
    assert [_red, _green, _blue, 77] = adjusted([10, 100, 200, 77], brightness: 1.2, gamma: 1.2)
  end

  test "keeps a grey image grey" do
    {:ok, grey} =
      2
      |> Image.new!(2, color: [100, 100, 100])
      |> Image.to_colorspace(:bw)

    assert {:ok, adjusted} = adjust(grey, brightness: 1.2, saturation: 2.0)
    assert Image.bands(adjusted) == 1
    assert_close(Image.get_pixel!(adjusted, 0, 0), [151], 1)
  end

  test "gives the sepia and monochrome of imgix" do
    for {tones, expected} <- @toned, {color, wanted} <- Enum.zip(@source, expected) do
      assert_close(adjusted(color, tones), wanted, 2)
    end
  end

  test "goes on past full sepia, as imgix does" do
    assert adjusted([150, 150, 150], sepia: 1.5) != adjusted([150, 150, 150], sepia: 1.0)
  end

  test "makes a colour image of a grey one when it tints" do
    {:ok, grey} =
      2
      |> Image.new!(2, color: [100, 100, 100])
      |> Image.to_colorspace(:bw)

    for tones <- [[sepia: 1.0], [tint: [51, 102, 153]]] do
      assert {:ok, toned} = adjust(grey, tones)
      assert [red, _green, blue] = Image.get_pixel!(toned, 0, 0)
      assert red != blue
    end
  end

  test "keeps the transparency when it tints" do
    assert [_red, _green, _blue, 77] = adjusted([10, 100, 200, 77], sepia: 1.0, tint: [255, 0, 0])
  end
end
