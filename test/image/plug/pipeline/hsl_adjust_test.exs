defmodule Image.Plug.Pipeline.HslAdjustTest do
  use ExUnit.Case, async: true

  alias Image.Plug.Pipeline.HslAdjust
  alias Image.Plug.Pipeline.Operations

  doctest HslAdjust

  # What Cloudinary makes of one colour, measured on res.cloudinary.com,
  # 2026-12-12.
  @live [
    {[brightness: 0.8], [209, 58, 33], [167, 47, 26]},
    {[brightness: 0.8], [218, 186, 139], [201, 154, 85]},
    {[saturation: 1.6], [209, 58, 33], [255, 21, 0]},
    {[saturation: 1.6], [25, 172, 228], [0, 199, 255]},
    {[saturation: 0.0], [217, 192, 151], [184, 184, 184]},
    {[saturation: 0.0], [154, 195, 228], [191, 191, 191]},
    {[contrast: 1.6], [154, 195, 228], [170, 221, 244]},
    {[contrast: 1.6], [209, 58, 33], [232, 33, 14]},
    {[contrast: 0.0], [168, 134, 87], [144, 130, 111]},
    {[contrast: 0.0], [135, 108, 73], [130, 120, 104]},
    {[gamma: 2.5], [81, 176, 228], [161, 220, 244]},
    {[gamma: 0.5], [121, 92, 72], [57, 33, 20]},
    {[gamma: 0.5], [189, 146, 93], [141, 83, 34]}
  ]

  defp adjusted(color, strengths) do
    {:ok, image} =
      2
      |> Image.new!(2, color: color)
      |> adjust(strengths)

    Image.get_pixel!(image, 0, 0)
  end

  defp adjust(image, strengths) do
    HslAdjust.apply(image, struct!(%Operations.Adjust{method: :hsl}, strengths))
  end

  defp assert_close(actual, expected, tolerance) do
    for {channel, wanted} <- Enum.zip(actual, expected) do
      assert_in_delta channel, wanted, tolerance, "#{inspect(actual)} is not #{inspect(expected)}"
    end
  end

  test "gives the colours that Cloudinary gives" do
    for {strengths, color, expected} <- @live do
      assert_close(adjusted(color, strengths), expected, 1)
    end
  end

  # What `e_grayscale` makes of one colour, measured on res.cloudinary.com,
  # 2026-12-12.
  test ":luma has the grey that Cloudinary gives" do
    for {color, grey} <- [{[255, 0, 0], 54}, {[209, 58, 33], 88}, {[154, 195, 228], 189}] do
      assert_close(adjusted(color, method: :luma, saturation: 0.0), [grey, grey, grey], 1)
    end
  end

  test ":luma mixes the colour with its grey, and leaves the rest to :hsl" do
    color = [40, 100, 200]
    assert adjusted(color, method: :luma) == color
    assert adjusted(color, method: :luma, saturation: 0.5) == [67, 97, 147]

    for strengths <- [[brightness: 1.2], [contrast: 1.5], [gamma: 0.7]] do
      assert adjusted(color, [method: :luma] ++ strengths) == adjusted(color, strengths)
    end
  end

  test "changes no colour when every strength is 1.0" do
    for color <- [[0, 0, 0], [255, 255, 255], [10, 100, 200], [255, 0, 0]] do
      assert adjusted(color, []) == color
    end
  end

  test "leaves black and white as they are, but for a darker white" do
    for strengths <- [[contrast: 2.0], [contrast: 0.0], [gamma: 2.5], [gamma: 0.5]] do
      assert adjusted([0, 0, 0], strengths) == [0, 0, 0]
      assert adjusted([255, 255, 255], strengths) == [255, 255, 255]
    end

    assert adjusted([0, 0, 0], brightness: 2.0, saturation: 2.0) == [0, 0, 0]
    assert adjusted([255, 255, 255], brightness: 0.5, saturation: 2.0) == [128, 128, 128]
  end

  test "takes the strongest contrast and gamma for any beyond them" do
    color = [40, 100, 200]
    assert adjusted(color, contrast: 9.0) == adjusted(color, contrast: 2.0)
    assert adjusted(color, contrast: -9.0) == adjusted(color, contrast: 0.0)
    assert adjusted(color, gamma: 9.0) == adjusted(color, gamma: 2.5)
    assert adjusted(color, gamma: -9.0) == adjusted(color, gamma: 0.5)
  end

  test "takes any brightness and saturation" do
    assert adjusted([40, 100, 200], brightness: 1.0e7) == [255, 255, 255]
    assert adjusted([40, 100, 200], brightness: 0.0) == [0, 0, 0]
    assert adjusted([40, 100, 200], saturation: 1.0e7) == [0, 0, 255]
    assert adjusted([40, 100, 200], saturation: -1.0) == [200, 140, 40]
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
    assert_close(Image.get_pixel!(adjusted, 0, 0), [120], 1)
  end
end
