defmodule Image.Plug.Provider.Number do
  @moduledoc """
  Reads the decimal numbers in a provider's URL, such as the `1.5` of
  `dpr=1.5`.

  `parse/1` takes only what a CDN takes: digits, with a fraction or
  without. A sign, an exponent (`1e3`) or a number too long to be a size
  in pixels is not one.

  `parse_integer/1` and `parse_float/1` are `Integer.parse/1` and
  `Float.parse/1` for a number in a URL, kept to a size that arithmetic
  can take: an integer of 400 digits cannot be multiplied by a float. No
  option has a use for a number of a billion or more, so an integer that
  large is refused, and a float is read as 999 999 999, which the options
  that limit a value then limit.

  """

  @largest 999_999_999

  @number ~r/\A\d{1,9}(?:\.\d{0,9})?\z/

  @doc """
  Parses a number that is not negative.

  ### Arguments

  * `value` is the string to parse.

  ### Returns

  * `{:ok, number}`, an integer when there is no fraction or the fraction
    is zero and a float otherwise, or

  * `:error`.

  ### Examples

      iex> Image.Plug.Provider.Number.parse("1.5")
      {:ok, 1.5}

      iex> Image.Plug.Provider.Number.parse("2.0")
      {:ok, 2}

      iex> Image.Plug.Provider.Number.parse("1e3")
      :error

  """
  @spec parse(String.t()) :: {:ok, number()} | :error
  def parse(value) when is_binary(value) do
    if Regex.match?(@number, value) do
      {number, _rest} = Float.parse(value)
      {:ok, whole(number)}
    else
      :error
    end
  end

  @doc """
  Parses an integer at the start of a string, as `Integer.parse/1` does,
  and refuses one of a billion or more.

  ### Arguments

  * `value` is the string to parse.

  ### Returns

  * `{integer, rest}`, with the rest of the string after the integer, or

  * `:error` when the string does not start with an integer, or with one
    further from zero than 999 999 999.

  ### Examples

      iex> Image.Plug.Provider.Number.parse_integer("-12px")
      {-12, "px"}

      iex> Image.Plug.Provider.Number.parse_integer("1000000000")
      :error

  """
  @spec parse_integer(String.t()) :: {integer(), String.t()} | :error
  def parse_integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {integer, _rest} when abs(integer) > @largest -> :error
      parsed -> parsed
    end
  end

  @doc """
  Parses a decimal number at the start of a string, as `Float.parse/1`
  does, and keeps it between -999 999 999 and 999 999 999.

  ### Arguments

  * `value` is the string to parse.

  ### Returns

  * `{float, rest}`, with the rest of the string after the number, or

  * `:error` when the string does not start with a number, or with one too
    large for a float.

  ### Examples

      iex> Image.Plug.Provider.Number.parse_float("0.5x")
      {0.5, "x"}

      iex> Image.Plug.Provider.Number.parse_float("1e300")
      {999_999_999.0, ""}

  """
  @spec parse_float(String.t()) :: {float(), String.t()} | :error
  def parse_float(value) when is_binary(value) do
    case Float.parse(value) do
      {number, rest} ->
        {min(max(number, -@largest / 1), @largest / 1), rest}

      :error ->
        :error
    end
  end

  defp whole(number) do
    if number == trunc(number) do
      trunc(number)
    else
      number
    end
  end
end
