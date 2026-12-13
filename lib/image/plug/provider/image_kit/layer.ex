defmodule Image.Plug.Provider.ImageKit.Layer do
  @moduledoc """
  Reads the layers of an ImageKit transform string,
  `l-image,i-<path>,…,l-end`.

  `split/1` divides a transform string into its stages and parameters,
  keeping each layer whole, since a layer holds commas and colons of its
  own. `source/1` and `position/1` read the parameters that say which image
  a layer draws and where. The remaining parameters are transforms, which
  `Image.Plug.Provider.ImageKit.Options` parses as it does those of the main
  image.

  ### Position

  Measured on ImageKit's CDN. A layer is centred unless `lfo` or an offset
  says otherwise, and is always kept inside the image.

  * `lfo` places it against a side or a corner, and is ignored when there is
    an offset.

  * `lx` and `ly` are the distance from the left and the top of the image to
    those of the layer, or, with an `N`, from the right and the bottom. With
    one of them only, the other is 0.

  * `lxc` and `lyc` are the same distances to the centre of the layer.

  * `lap` is the point of the image the offsets start from, the top left
    corner without it. An `N` then means to the left of or above the point.

  """

  alias Image.Plug.{Error, Source}
  alias Image.Plug.Pipeline.Operations

  # ImageKit draws layers within layers to this depth.
  @max_depth 3

  # The share of the width and the height at which each place is.
  @places %{
    "top_left" => {0.0, 0.0},
    "top" => {0.5, 0.0},
    "top_right" => {1.0, 0.0},
    "left" => {0.0, 0.5},
    "center" => {0.5, 0.5},
    "right" => {1.0, 0.5},
    "bottom_left" => {0.0, 1.0},
    "bottom" => {0.5, 1.0},
    "bottom_right" => {1.0, 1.0}
  }

  @number_regex ~r/\A(N?)(\d{1,6})(?:\.\d{1,6})?\z/

  @typedoc """
  A parameter: its text, or the type and the contents of a layer.
  """
  @type entry :: String.t() | {:layer, String.t(), String.t()}

  @doc """
  Divides a transform string into stages, each a list of parameters.

  ### Arguments

  * `string` is the transform string, with `:` between stages.

  ### Returns

  * `{:ok, stages}`, each stage a list of strings and of
    `{:layer, type, contents}` tuples. Empty stages are left out, or

  * `{:error, %Image.Plug.Error{tag: :invalid_option}}` when a layer has no
    `l-end`, an `l-end` has no layer, or layers are more than three deep.

  ### Examples

      iex> Image.Plug.Provider.ImageKit.Layer.split("w-400,l-image,i-a.png,w-50,l-end:rt-90")
      {:ok, [["w-400", {:layer, "image", "i-a.png,w-50"}], ["rt-90"]]}

      iex> {:error, error} = Image.Plug.Provider.ImageKit.Layer.split("l-image,i-a.png")
      iex> error.tag
      :invalid_option

  """
  @spec split(String.t()) :: {:ok, [[entry()]]} | {:error, Error.t()}
  def split(string) when is_binary(string) do
    ~r/[^,:]+|[,:]/
    |> Regex.scan(string)
    |> Enum.map(fn [token] -> token end)
    |> split_tokens([], [])
  end

  defp split_tokens([], stage, stages) do
    {:ok, Enum.reverse(end_stage(stage, stages))}
  end

  defp split_tokens(["," | rest], stage, stages) do
    split_tokens(rest, stage, stages)
  end

  defp split_tokens([":" | rest], stage, stages) do
    split_tokens(rest, [], end_stage(stage, stages))
  end

  defp split_tokens(["l-end" | _rest], _stage, _stages) do
    {:error, invalid("l-end", "there is no layer to end")}
  end

  defp split_tokens(["l-" <> type | rest], stage, stages) do
    with {:ok, contents, rest} <- take_layer(rest, 1, []) do
      split_tokens(rest, [{:layer, type, contents} | stage], stages)
    end
  end

  defp split_tokens([entry | rest], stage, stages) do
    split_tokens(rest, [entry | stage], stages)
  end

  defp end_stage([], stages) do
    stages
  end

  defp end_stage([_ | _] = stage, stages) do
    [Enum.reverse(stage) | stages]
  end

  # The contents of a layer, up to the `l-end` that is its own.
  defp take_layer(_tokens, depth, _taken) when depth > @max_depth do
    {:error, invalid("l", "layers are more than #{@max_depth} deep")}
  end

  defp take_layer([], _depth, _taken) do
    {:error, invalid("l", "a layer has no l-end")}
  end

  defp take_layer(["l-end" | rest], 1, taken) do
    {:ok, contents(taken), rest}
  end

  defp take_layer(["l-end" = token | rest], depth, taken) do
    take_layer(rest, depth - 1, [token | taken])
  end

  defp take_layer(["l-" <> _type = token | rest], depth, taken) do
    take_layer(rest, depth + 1, [token | taken])
  end

  defp take_layer([token | rest], depth, taken) do
    take_layer(rest, depth, [token | taken])
  end

  defp contents(taken) do
    taken
    |> Enum.reverse()
    |> IO.iodata_to_binary()
    |> String.trim(",")
  end

  @doc """
  Reads which image a layer draws.

  ### Arguments

  * `parameters` is a map of the layer's parameters. `"i"` is a path, with
    `@@` for `/`, and `"ie"` is the base64 of a path or of a whole URL.

  ### Returns

  * `{:ok, source}`, an `Image.Plug.Source`, or

  * `{:error, %Image.Plug.Error{}}` when there is no image, or it is not one
    that can be read.

  ### Examples

      iex> {:ok, source} = Image.Plug.Provider.ImageKit.Layer.source(%{"i" => "logos@@a.png"})
      iex> {source.kind, source.ref}
      {:path, "/logos/a.png"}

      iex> encoded = Base.encode64("https://example.com/a.png")
      iex> {:ok, source} = Image.Plug.Provider.ImageKit.Layer.source(%{"ie" => encoded})
      iex> {source.kind, source.ref}
      {:url, "https://example.com/a.png"}

  """
  @spec source(%{optional(String.t()) => String.t()}) :: {:ok, Source.t()} | {:error, Error.t()}
  def source(%{"i" => "ik_canvas"}) do
    {:error, unsupported("i", "imagekit solid colour layers (`i-ik_canvas`) are not implemented")}
  end

  def source(%{"i" => path}) when path != "" do
    path
    |> String.replace("@@", "/")
    |> path_or_url()
  end

  def source(%{"ie" => encoded}) when encoded != "" do
    with {:ok, decoded} <- decode(encoded) do
      path_or_url(decoded)
    end
  end

  def source(_parameters) do
    {:error, invalid("l-image", "there is no image: give i-<path> or ie-<base64>")}
  end

  # A `+` that is not escaped in a query arrives as a space.
  defp decode(encoded) do
    standard =
      encoded
      |> String.replace([" ", "-"], "+")
      |> String.replace("_", "/")
      |> String.trim_trailing("=")

    case Base.decode64(standard, padding: false) do
      {:ok, decoded} -> readable(decoded, encoded)
      :error -> {:error, invalid("ie", encoded)}
    end
  end

  defp readable(decoded, encoded) do
    if String.printable?(decoded) do
      {:ok, String.trim(decoded)}
    else
      {:error, invalid("ie", encoded)}
    end
  end

  defp path_or_url("http://" <> _rest = url) do
    Source.url(url)
  end

  defp path_or_url("https://" <> _rest = url) do
    Source.url(url)
  end

  defp path_or_url(path) do
    Source.path("/" <> String.trim_leading(path, "/"))
  end

  @doc """
  Reads where a layer is placed.

  ### Arguments

  * `parameters` is a map of the layer's parameters, of which `"lx"`,
    `"ly"`, `"lxc"`, `"lyc"`, `"lap"` and `"lfo"` are read.

  ### Returns

  * `{:ok, position}`, a position of `Image.Plug.Pipeline.Operations.Draw.Layer`,
    or

  * `{:error, %Image.Plug.Error{}}` for an offset or an anchor that is not
    one, both offsets of an axis, or an anchor without an offset, which
    ImageKit refuses too.

  ### Examples

      iex> Image.Plug.Provider.ImageKit.Layer.position(%{})
      {:ok, {:inside, :center, :center}}

      iex> Image.Plug.Provider.ImageKit.Layer.position(%{"lx" => "N10", "ly" => "20"})
      {:ok, {:inside, {1.0, 1.0, -10}, {0.0, 0.0, 20}}}

  """
  @spec position(%{optional(String.t()) => String.t()}) ::
          {:ok, Operations.Draw.Layer.position()} | {:error, Error.t()}
  def position(parameters) do
    with {:ok, across} <- offset(parameters, "lx", "lxc"),
         {:ok, down} <- offset(parameters, "ly", "lyc"),
         {:ok, anchor} <- anchor(parameters) do
      place(across, down, anchor, Map.get(parameters, "lfo"))
    end
  end

  defp place(nil, nil, nil, focus) do
    {across, down} = Map.get(@places, focus, {0.5, 0.5})
    {:ok, {:inside, against(across), against(down)}}
  end

  defp place(nil, nil, _anchor, _focus) do
    {:error, invalid("lap", "an anchor needs an offset: lx, ly, lxc or lyc")}
  end

  defp place(across, down, anchor, _focus) do
    {across_point, down_point} = anchor || {nil, nil}
    {:ok, {:inside, axis(across, across_point), axis(down, down_point)}}
  end

  defp against(0.5) do
    :center
  end

  defp against(place) do
    {place, place, 0}
  end

  defp axis(nil, point) do
    {point || 0.0, 0.0, 0}
  end

  # Without an anchor a negative offset is measured from the far edge.
  defp axis({edge, :negative, pixels}, nil) do
    axis({edge, :negative, pixels}, 1.0)
  end

  defp axis({:near, :negative, pixels}, point) do
    {point, 1.0, -pixels}
  end

  defp axis({:near, :positive, pixels}, point) do
    {point || 0.0, 0.0, pixels}
  end

  defp axis({:center, :negative, pixels}, point) do
    {point, 0.5, -pixels}
  end

  defp axis({:center, :positive, pixels}, point) do
    {point || 0.0, 0.5, pixels}
  end

  defp offset(parameters, near, center) do
    case parameters do
      %{^near => _near, ^center => value} ->
        {:error, invalid(center, "#{value}, with #{near} as well")}

      %{^near => value} ->
        parse_offset(near, :near, value)

      %{^center => value} ->
        parse_offset(center, :center, value)

      _neither ->
        {:ok, nil}
    end
  end

  # ImageKit cuts off decimals.
  defp parse_offset(key, edge, value) do
    case Regex.run(@number_regex, value) do
      [_all, "N", pixels] -> {:ok, {edge, :negative, String.to_integer(pixels)}}
      [_all, "", pixels] -> {:ok, {edge, :positive, String.to_integer(pixels)}}
      nil -> {:error, offset_error(key, value)}
    end
  end

  defp offset_error(key, value) do
    if String.contains?(value, "_") do
      unsupported(key, "imagekit arithmetic expressions are not implemented")
    else
      invalid(key, value)
    end
  end

  defp anchor(%{"lap" => value}) do
    case Map.fetch(@places, value) do
      {:ok, point} -> {:ok, point}
      :error -> {:error, invalid("lap", value)}
    end
  end

  defp anchor(_parameters) do
    {:ok, nil}
  end

  defp invalid(key, value) do
    Error.new(:invalid_option, "invalid value for imagekit layer option",
      details: %{key: key, value: value}
    )
  end

  defp unsupported(key, message) do
    Error.new(:unsupported_option, message, details: %{key: key})
  end
end
