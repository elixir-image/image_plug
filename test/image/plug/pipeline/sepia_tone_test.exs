defmodule Image.Plug.Pipeline.SepiaToneTest do
  use ExUnit.Case, async: true

  alias Image.Plug.Pipeline.SepiaTone

  doctest SepiaTone

  defp toned(image, strength) do
    assert {:ok, toned} = SepiaTone.apply(image, strength)
    toned
  end

  # Measured on res.cloudinary.com, 2026-12-13: `e_sepia` of an image of one
  # colour, and of the transparent Cloudinary icon, whose pixels are mostly
  # transparent black or opaque blue.
  test "gives an image of one colour the tone of the live CDN" do
    image = Image.new!(4, 4, color: [51, 102, 153])
    assert Image.get_pixel!(toned(image, 0.8), 0, 0) == [151, 116, 63]
  end

  test "counts transparent pixels, as the live CDN does" do
    image =
      10
      |> Image.new!(10, color: [0, 0, 0, 0])
      |> Image.Draw.rect!(0, 0, 10, 3, color: [52, 72, 197, 255])

    for {strength, transparent, blue} <- [
          {0.8, [56, 0, 0, 0], [255, 241, 36, 255]},
          {0.4, [64, 15, 0, 0], [255, 255, 0, 255]}
        ] do
      result = toned(image, strength)
      assert Image.get_pixel!(result, 5, 8) == transparent
      assert Image.get_pixel!(result, 5, 1) == blue
    end
  end

  test "stretches the tones of the image as a whole" do
    image =
      20
      |> Image.new!(10, color: [20, 20, 20])
      |> Image.Draw.rect!(10, 0, 10, 10, color: [230, 230, 230])

    result = toned(image, 0.8)

    # The luma of the darkest becomes black and that of the brightest white,
    # which leaves the red of one and the blue of the other.
    assert [_red, 0, 0] = Image.get_pixel!(result, 0, 0)
    assert [255, 255, _blue] = Image.get_pixel!(result, 15, 5)
  end

  test "makes a colour image of a greyscale one" do
    {:ok, grey} = Image.to_colorspace(Image.new!(4, 4, color: [51, 102, 153]), :bw)
    result = toned(grey, 0.8)

    assert Image.bands(result) == 3
    assert [red, green, blue] = Image.get_pixel!(result, 0, 0)
    assert red > green and green > blue
  end

  test "takes any strength, as the live CDN does" do
    image = Image.new!(4, 4, color: [51, 102, 153])

    for strength <- [-1.0, 0.0, 0.01, 2.0, 10.0] do
      assert Image.shape(toned(image, strength)) == {4, 4, 3}
    end

    # Strength 0 is mostly yellow on the live CDN, not the image as it was.
    assert [255, 255, blue] = Image.get_pixel!(toned(image, 0.0), 0, 0)
    assert blue < 153
  end
end
