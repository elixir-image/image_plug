defmodule Image.Plug.Provider.Imgix.Watermark do
  @moduledoc """
  Parses imgix's watermark parameters into
  `Image.Plug.Pipeline.Operations.Draw.Layer` structs.

  `mark` is the watermark's URL. Up to three more layers are
  `mark[1]` to `mark[3]`, each styled by its own indexed parameters
  (`mark-w[1]`); styles do not carry from one layer to another. Every
  parameter also has imgix's unhyphenated spelling (`markalign`).

  The semantics were measured on the live CDN:

  * `mark-w` / `mark-h` — pixels, or a decimal fraction of the base
    image less `mark-pad` on both sides. One alone keeps the watermark's
    aspect ratio. `mark-scale` — a percentage of the base width less
    one `mark-pad`; either of `mark-w` or `mark-h` overrides it.

  * `mark-fit` — `clip` (the default), `crop`, `max` or `scale`.

  * `mark-align` — `top`, `middle` or `bottom` and `left`, `center` or
    `right`, by default `bottom,right`. An aligned edge is `mark-pad`
    (default 5) from the base's: pixels, or a decimal fraction of the
    base on each axis. Centred axes take no padding.

  * `mark-x` / `mark-y` — the position of the watermark's `mark-anchor`
    point from the base's top-left: by default the watermark's top-left
    corner, else alignment words (an axis with none is centred) or a
    fraction of the watermark on each axis. The offsets are
    pixels, which may be negative, or a decimal fraction of the base.
    Each replaces the alignment and padding of its own axis.

  * `mark-alpha` — opacity, 0 to 100. `mark-rot` — degrees
    counter-clockwise, any angle, with transparent corners; padding
    applies to the rotated watermark.

  * `mark-tile=grid` — tiles the watermark `mark-pad` apart over the
    base. imgix's own tiling with an alignment other than its default
    `top,left` is inconsistent (an explicit `bottom,right` draws one
    tile), so the alignment is not applied to a tiled watermark.

  * `mark-base` — a URL prefix for a relative `mark`.

  * `mark-if-min-width` / `mark-if-min-height` — the watermark is drawn
    only on a base at least this size. Unindexed, they apply to every
    layer unless the layer has its own.

  """

  alias Image.Plug.Error
  alias Image.Plug.Pipeline.Operations
  alias Image.Plug.Provider.Number

  # A watermark key: `mark`, `mark-<name>` or `mark<name>`, then an
  # optional layer index.
  @mark_key ~r/\Amark(?:-?(w|h|x|y|fit|align|alpha|pad|rot|scale|tile|anchor|base)|-(if-min-width|if-min-height))?(?:\[([1-3])\])?\z/

  @default_pad 5

  @fits %{"clip" => :contain, "crop" => :cover, "max" => :scale_down, "scale" => :squeeze}

  @vertical %{"top" => :top, "middle" => :middle, "bottom" => :bottom}
  @horizontal %{"left" => :left, "center" => :center, "right" => :right}

  @doc """
  Takes the watermark parameters out of decoded imgix query parameters
  and builds a layer for each watermark.

  ### Arguments

  * `params` is a map of decoded query parameters.

  ### Returns

  * `{:ok, layers, other_params}` where `layers` is a list of
    `Image.Plug.Pipeline.Operations.Draw.Layer`, in drawing order, and
    `other_params` are the parameters that are not watermark
    parameters, or

  * `{:error, %Image.Plug.Error{tag: :invalid_option}}` for an invalid
    value.

  ### Examples

      iex> {:ok, [layer], %{"w" => "400"}} =
      ...>   Image.Plug.Provider.Imgix.Watermark.layers(%{
      ...>     "w" => "400",
      ...>     "mark" => "https://example.com/logo.png",
      ...>     "mark-align" => "top,left",
      ...>     "mark-alpha" => "50"
      ...>   })
      iex> {layer.position, layer.opacity}
      {{:offset, [left: 5, top: 5]}, 0.5}

  """
  @spec layers(%{optional(String.t()) => String.t()}) ::
          {:ok, [Operations.Draw.Layer.t()], %{optional(String.t()) => String.t()}}
          | {:error, Error.t()}
  def layers(params) do
    {marks, others} =
      Enum.split_with(params, fn {key, _value} -> Regex.match?(@mark_key, key) end)

    by_layer = Enum.group_by(marks, &layer_index/1, &named_value/1)
    shared = Map.get(by_layer, 0, [])

    with {:ok, layers} <- build_layers(Enum.sort(Map.keys(by_layer)), by_layer, shared, []) do
      {:ok, layers, Map.new(others)}
    end
  end

  defp layer_index({key, _value}) do
    case Regex.run(@mark_key, key) do
      [_key, _name, _gate, index] -> String.to_integer(index)
      _unindexed -> 0
    end
  end

  # The parameter's canonical name (`"mark"`, `"w"`, `"if-min-width"`),
  # its original key for error reports, and its value.
  defp named_value({key, value}) do
    name =
      case Regex.run(@mark_key, key) do
        [_key] -> "mark"
        [_key, "", gate | _index] when gate != "" -> gate
        [_key, "" | _index] -> "mark"
        [_key, name | _rest] -> name
      end

    {name, {key, value}}
  end

  defp build_layers([], _by_layer, _shared, layers) do
    {:ok, Enum.reverse(layers)}
  end

  defp build_layers([index | rest], by_layer, shared, layers) do
    params = Map.new(Map.fetch!(by_layer, index))

    case build_layer(params, Map.new(shared)) do
      {:ok, nil} -> build_layers(rest, by_layer, shared, layers)
      {:ok, layer} -> build_layers(rest, by_layer, shared, [layer | layers])
      {:error, _} = error -> error
    end
  end

  # A layer without a `mark` URL draws nothing; its styles are ignored.
  defp build_layer(params, shared) do
    if Map.has_key?(params, "mark") do
      do_build_layer(params, shared)
    else
      {:ok, nil}
    end
  end

  defp do_build_layer(params, shared) do
    with {:ok, source} <- source(params, shared),
         {:ok, pad} <- optional(params, "pad", &parse_pad/1, @default_pad),
         {:ok, width} <- optional(params, "w", &parse_size/1, nil),
         {:ok, height} <- optional(params, "h", &parse_size/1, nil),
         {:ok, scale} <- optional(params, "scale", &parse_scale/1, nil),
         {:ok, fit} <- optional(params, "fit", &parse_fit/1, :contain),
         {:ok, alpha} <- optional(params, "alpha", &parse_alpha/1, 1.0),
         {:ok, rotate} <- optional(params, "rot", &parse_rotation/1, 0),
         {:ok, repeat} <- optional(params, "tile", &parse_tile/1, false),
         {:ok, align} <- optional(params, "align", &parse_align/1, {:bottom, :right}),
         {:ok, x} <- optional(params, "x", &parse_offset/1, nil),
         {:ok, y} <- optional(params, "y", &parse_offset/1, nil),
         {:ok, anchor} <- optional(params, "anchor", &parse_anchor/1, {0.0, 0.0}),
         {:ok, min_width} <- gate(params, shared, "if-min-width"),
         {:ok, min_height} <- gate(params, shared, "if-min-height") do
      {:ok,
       %Operations.Draw.Layer{
         source: source,
         width: width || scaled_width(scale, height),
         height: height,
         fit: fit,
         opacity: alpha,
         rotate: rotate,
         repeat: repeat,
         position: position(repeat, align, pad, x, y),
         anchor: anchor,
         margin: pad,
         min_base: {min_width, min_height}
       }}
    end
  end

  defp source(params, shared) do
    {_key, mark} = Map.fetch!(params, "mark")

    case Map.get(params, "base") || Map.get(shared, "base") do
      {_base_key, base} -> Image.Plug.Source.url(join_base(base, mark))
      nil -> Image.Plug.Source.url(mark)
    end
  end

  defp join_base(base, mark) do
    if String.contains?(mark, "://") do
      mark
    else
      String.trim_trailing(base, "/") <> "/" <> String.trim_leading(mark, "/")
    end
  end

  # `mark-scale` sizes the width unless `mark-w` or `mark-h` is given.
  defp scaled_width(nil, _height) do
    nil
  end

  defp scaled_width(_scale, height) when not is_nil(height) do
    nil
  end

  defp scaled_width(scale, nil) do
    {:fraction, scale / 100, 1}
  end

  # A tiled watermark is laid out by its grid. Otherwise each aligned
  # edge is `pad` from the base's, and `mark-x` / `mark-y` replace the
  # alignment of their axis.
  defp position(:grid, _align, _pad, _x, _y) do
    nil
  end

  defp position(false, {vertical, horizontal}, pad, x, y) do
    sides = horizontal_side(horizontal, pad, x) ++ vertical_side(vertical, pad, y)

    case sides do
      [] -> nil
      [_ | _] -> {:offset, sides}
    end
  end

  defp horizontal_side(_horizontal, _pad, x) when not is_nil(x) do
    [left: x]
  end

  defp horizontal_side(:left, pad, nil) do
    [left: pad]
  end

  defp horizontal_side(:right, pad, nil) do
    [right: pad]
  end

  defp horizontal_side(:center, _pad, nil) do
    []
  end

  defp vertical_side(_vertical, _pad, y) when not is_nil(y) do
    [top: y]
  end

  defp vertical_side(:top, pad, nil) do
    [top: pad]
  end

  defp vertical_side(:bottom, pad, nil) do
    [bottom: pad]
  end

  defp vertical_side(:middle, _pad, nil) do
    []
  end

  defp gate(params, shared, name) do
    case Map.get(params, name) || Map.get(shared, name) do
      nil -> {:ok, 0}
      {key, value} -> parse_non_negative(key, value)
    end
  end

  defp optional(params, name, parser, default) do
    case Map.get(params, name) do
      nil -> {:ok, default}
      {key, value} -> wrap(parser.(value), key, value)
    end
  end

  defp wrap({:ok, _parsed} = success, _key, _value) do
    success
  end

  defp wrap(:error, key, value) do
    {:error, invalid(key, value)}
  end

  # ---------- values ----------

  # A whole number is pixels and a decimal a fraction of the base.
  defp parse_size(value) do
    case parse_number(value) do
      {:integer, pixels} when pixels > 0 -> {:ok, pixels}
      {:float, fraction} when fraction > 0 and fraction <= 1 -> {:ok, {:fraction, fraction, 2}}
      _other -> :error
    end
  end

  defp parse_pad(value) do
    case parse_number(value) do
      {:integer, pixels} when pixels >= 0 -> {:ok, pixels}
      {:float, fraction} when fraction >= 0 and fraction <= 1 -> {:ok, {:fraction, fraction}}
      _other -> :error
    end
  end

  defp parse_offset(value) do
    case parse_number(value) do
      {:integer, pixels} -> {:ok, pixels}
      {:float, fraction} when fraction >= -1 and fraction <= 1 -> {:ok, {:fraction, fraction}}
      _other -> :error
    end
  end

  defp parse_scale(value) do
    case parse_number(value) do
      {_kind, percent} when percent > 0 -> {:ok, percent}
      _other -> :error
    end
  end

  defp parse_alpha(value) do
    case parse_number(value) do
      {:integer, alpha} when alpha in 0..100 -> {:ok, alpha / 100}
      _other -> :error
    end
  end

  # Counter-clockwise degrees, as the layer's clockwise rotation.
  defp parse_rotation(value) do
    case parse_number(value) do
      {:integer, degrees} -> {:ok, Integer.mod(-degrees, 360)}
      {:float, degrees} -> {:ok, :math.fmod(360 - :math.fmod(degrees, 360), 360)}
      :error -> :error
    end
  end

  defp parse_fit(value) do
    Map.fetch(@fits, value)
  end

  defp parse_tile("grid") do
    {:ok, :grid}
  end

  defp parse_tile(_value) do
    :error
  end

  # Each word sets its axis; an axis with no word keeps its default.
  defp parse_align(value) do
    parse_align_from(value, {:bottom, :right})
  end

  defp align_word(word, vertical, horizontal) do
    cond do
      Map.has_key?(@vertical, word) -> {:cont, {:ok, {Map.fetch!(@vertical, word), horizontal}}}
      Map.has_key?(@horizontal, word) -> {:cont, {:ok, {vertical, Map.fetch!(@horizontal, word)}}}
      true -> {:halt, :error}
    end
  end

  # Alignment words, an axis with none centred, or a fraction of the
  # watermark on each axis.
  defp parse_anchor(value) do
    case String.split(value, ",", trim: true) do
      [x, y] -> anchor_pair(parse_number(x), parse_number(y), value)
      _words -> anchor_words(value)
    end
  end

  defp anchor_pair({_x_kind, x}, {_y_kind, y}, _value)
       when x >= 0 and x <= 1 and y >= 0 and y <= 1 do
    {:ok, {x * 1.0, y * 1.0}}
  end

  defp anchor_pair(_x, _y, value) do
    anchor_words(value)
  end

  defp anchor_words(value) do
    with {:ok, {vertical, horizontal}} <- parse_align_from(value, {:middle, :center}) do
      {:ok, {anchor_fraction(horizontal), anchor_fraction(vertical)}}
    end
  end

  defp parse_align_from(value, default) do
    value
    |> String.split(",", trim: true)
    |> Enum.reduce_while({:ok, default}, fn word, {:ok, {vertical, horizontal}} ->
      align_word(String.trim(word), vertical, horizontal)
    end)
  end

  defp anchor_fraction(side) when side in [:top, :left] do
    0.0
  end

  defp anchor_fraction(side) when side in [:middle, :center] do
    0.5
  end

  defp anchor_fraction(side) when side in [:bottom, :right] do
    1.0
  end

  defp parse_non_negative(key, value) do
    case parse_number(value) do
      {:integer, pixels} when pixels >= 0 -> {:ok, pixels}
      _other -> {:error, invalid(key, value)}
    end
  end

  defp parse_number(value) do
    case Number.parse_integer(value) do
      {integer, ""} -> {:integer, integer}
      _not_integer -> parse_float(value)
    end
  end

  defp parse_float(value) do
    case Number.parse_float(value) do
      {float, ""} -> {:float, float}
      _not_number -> :error
    end
  end

  defp invalid(key, value) do
    Error.new(:invalid_option, "invalid value for imgix option",
      details: %{key: key, value: value}
    )
  end
end
