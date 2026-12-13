defmodule Image.Plug.Pipeline.Operations.PixelateTest do
  use ExUnit.Case, async: true
  doctest Image.Plug.Pipeline.Operations.Pixelate

  alias Image.Plug.Pipeline.Operations.Pixelate

  # The blocks across and down that live Cloudinary gave `e_pixelate` at
  # each size, 2026-12-12.
  test "scale_for/3 gives the blocks Cloudinary gives without a value" do
    for {width, height, columns, rows} <- [
          {864, 576, 12, 8},
          {3000, 2000, 12, 8},
          {200, 400, 7, 14},
          {500, 100, 22, 4},
          {37, 300, 4, 28},
          {100, 67, 10, 7},
          {64, 64, 6, 6},
          {20, 20, 2, 2}
        ] do
      scale = Pixelate.scale_for({:auto, 1}, width, height)

      assert {width, height, round(width * scale), round(height * scale)} ==
               {width, height, columns, rows}
    end
  end

  test "scale_for/3 enlarges the blocks by the ratio" do
    assert_in_delta Pixelate.scale_for({:auto, 2}, 600, 400), 1 / 98, 0.0001
  end
end
