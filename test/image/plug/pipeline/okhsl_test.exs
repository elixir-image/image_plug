defmodule Image.Plug.Pipeline.OkhslTest do
  use ExUnit.Case, async: true

  alias Image.Plug.Pipeline.Okhsl

  doctest Okhsl

  describe "slopes/1" do
    test "are those of the cusp of each primary colour" do
      # The OKLab lightness, chroma and hue of red, green and blue.
      for {lightness, chroma, hue} <- [
            {0.628, 0.2577, 29.23},
            {0.8664, 0.2948, 142.5},
            {0.452, 0.3132, 264.06}
          ] do
        {below, above, _middle_below, _middle_above} = Okhsl.slopes(hue)
        assert_in_delta below, chroma / lightness, 0.01
        assert_in_delta above, chroma / (1 - lightness), 0.04
      end
    end
  end

  describe "bulge/2" do
    test "is 1 at the cusp and below it" do
      for hue <- 0..360//20 do
        assert_in_delta Okhsl.bulge(0.0, hue), 1.0, 1.0e-6
        assert Okhsl.bulge(-0.5, hue) == 1.0
      end
    end

    test "has a value for white" do
      assert Okhsl.bulge(1.0, 100) > 0.0
    end
  end
end
