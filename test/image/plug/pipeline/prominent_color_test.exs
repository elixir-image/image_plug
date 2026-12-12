defmodule Image.Plug.Pipeline.ProminentColorTest do
  use ExUnit.Case, async: true

  alias Image.Plug.Pipeline.ProminentColor

  doctest ProminentColor

  # A background with a patch of `share` of its area.
  defp patched(background, patch, share) do
    Image.new!(200, 100, color: background)
    |> Image.Draw.rect!(0, 0, round(200 * share), 100, color: patch)
  end

  defp picked(image) do
    assert {:ok, lab} = ProminentColor.pick(image)
    {:ok, color} = Color.new(lab, :lab)
    {:ok, hex} = Color.to_hex(color)
    hex
  end

  test "is the colour of the larger area when both are plain" do
    assert picked(patched([240, 240, 240], [144, 144, 144], 0.3)) == "#f0f0f0"
    assert picked(patched([240, 240, 240], [144, 144, 144], 0.7)) == "#909090"
  end

  # On the live CDN red wins from black at 4.5 times its area, and from white
  # too, and loses at 5.5 times.
  test "a saturated colour wins from five times its area of a plain one" do
    white = [255, 255, 255]
    assert picked(patched(white, [192, 8, 5], 1 / 5.5)) == "#c00805"
    assert picked(patched(white, [192, 8, 5], 1 / 6.5)) == "#ffffff"
    assert picked(patched(white, [192, 144, 96], 1 / 3.5)) == "#c09060"
    assert picked(patched(white, [192, 144, 96], 1 / 4.5)) == "#ffffff"
  end

  test "a colour that is nearly black does not win from one that is not" do
    assert picked(patched([10, 8, 9], [144, 144, 144], 0.3)) == "#909090"
  end

  test "is the mean of the shades around it" do
    image = patched([100, 140, 60], [104, 144, 64], 0.5)
    assert picked(image) == "#668e3e"
  end

  test "transparent pixels do not count" do
    image = Image.new!(100, 50, color: [192, 8, 5, 0])
    assert ProminentColor.pick(image) == :none

    half = Image.Draw.rect!(image, 0, 0, 20, 50, color: [144, 144, 144, 255])
    assert picked(half) == "#909090"
  end

  test "is the same in every kind of image, and at every size" do
    image = patched([240, 240, 240], [60, 120, 40], 0.5)

    for colorspace <- [:srgb, :rgb16, :lab, :scrgb] do
      assert picked(Image.to_colorspace!(image, colorspace)) == "#3c7828", inspect(colorspace)
    end

    assert picked(Image.to_colorspace!(image, :bw)) == "#f0f0f0"
    assert picked(Image.resize!(image, 8, interpolate: :nearest)) == "#3c7828"
    assert picked(Image.new!(1, 1, color: [60, 120, 40])) == "#3c7828"
    assert picked(Image.new!(1, 90_000, color: [60, 120, 40])) == "#3c7828"
  end
end
