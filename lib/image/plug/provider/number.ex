defmodule Image.Plug.Provider.Number do
  @moduledoc """
  Reads the decimal numbers in a provider's URL, such as the `1.5` of
  `dpr=1.5`.

  `parse/1` takes only what a CDN takes: digits, with a fraction or
  without. A sign, an exponent (`1e3`) or a number too long to be a size
  in pixels is not one.

  """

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

  defp whole(number) do
    if number == trunc(number) do
      trunc(number)
    else
      number
    end
  end
end
