defmodule Image.Plug.Pipeline.DisplayP3AdjustTest do
  use ExUnit.Case, async: true

  alias Image.Plug.Pipeline.DisplayP3Adjust
  alias Image.Plug.Pipeline.Ops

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

  defp adjusted(color, strengths) do
    {:ok, image} =
      2
      |> Image.new!(2, color: color)
      |> adjust(strengths)

    Image.get_pixel!(image, 0, 0)
  end

  defp adjust(image, strengths) do
    DisplayP3Adjust.apply(image, struct!(%Ops.Adjust{method: :display_p3}, strengths))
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
end
