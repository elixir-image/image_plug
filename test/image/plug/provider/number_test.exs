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

  test "parse_integer/1 reads what Integer.parse/1 does, below a billion" do
    for value <- ["12", "-12", "+12", "12px", "012", "", "px", "-", "1.5", "999999999"] do
      assert {value, Number.parse_integer(value)} == {value, Integer.parse(value)}
    end

    for value <- ["1000000000", "-1000000000", String.duplicate("9", 400)] do
      assert {value, Number.parse_integer(value)} == {value, :error}
    end
  end

  test "parse_float/1 reads what Float.parse/1 does, and keeps it below a billion" do
    for value <- ["12", "-1.5", "+1.5", "1.5px", "1e3", "", "px", ".5"] do
      assert {value, Number.parse_float(value)} == {value, Float.parse(value)}
    end

    assert Number.parse_float("1e300") == {999_999_999.0, ""}
    assert Number.parse_float("-1e300") == {-999_999_999.0, ""}
    assert Number.parse_float(String.duplicate("9", 400)) == :error
  end
end
