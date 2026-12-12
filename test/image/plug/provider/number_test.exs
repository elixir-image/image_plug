defmodule Image.Plug.Provider.NumberTest do
  use ExUnit.Case, async: true

  alias Image.Plug.Provider.Number

  doctest Number

  test "reads whole and decimal numbers" do
    for {value, number} <- [
          {"2", 2},
          {"2.0", 2},
          {"2.", 2},
          {"0", 0},
          {"0.5", 0.5},
          {"1.25", 1.25},
          {"007", 7}
        ] do
      assert {value, Number.parse(value)} == {value, {:ok, number}}
    end
  end

  test "refuses what no CDN reads as a number" do
    too_long = String.duplicate("9", 400)

    for value <- ["", ".", ".5", "-1", "+1", "1e3", "1.5.5", "1,5", "1.5x", " 1", "1\n", too_long] do
      assert {value, Number.parse(value)} == {value, :error}
    end
  end
end
