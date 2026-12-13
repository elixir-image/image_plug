defmodule Image.Plug.Pipeline.Operations.RotateTest do
  use ExUnit.Case, async: true
  doctest Image.Plug.Pipeline.Operations.Rotate

  alias Image.Plug.Pipeline.Operations.Rotate

  describe "normalise_angle/1" do
    test "integers stay integers in 0..359" do
      for {angle, expected} <- [{0, 0}, {360, 0}, {-1, 359}, {720, 0}, {-450, 270}] do
        assert Rotate.normalise_angle(angle) == expected
      end
    end

    test "floats land in 0.0 up to 360.0" do
      for {angle, expected} <- [{-0.5, 359.5}, {360.0, 0.0}, {-1.0e-20, 0.0}] do
        assert Rotate.normalise_angle(angle) == expected
      end
    end
  end
end
