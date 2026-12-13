defmodule Image.Plug.Provider.Cloudflare.Options do
  @moduledoc """
  Parses the comma-separated `<options>` segment of a Cloudflare
  Images URL into a canonical `Image.Plug.Pipeline`.

  Recognised keys (canonical name; aliases in parens):

  * Resize: `width` (`w`), `height` (`h`), `fit`, `gravity` (`g`),
    `dpr`, `zoom` / `face-zoom`.

  * Output: `quality` (`q`), `format` (`f`), `metadata`, `anim`,
    `compression`, `slow-connection-quality` (`scq`).

  * Effects: `background`, `blur`, `sharpen`, `brightness`,
    `contrast`, `gamma`, `saturation`.

  * Geometry: `rotate`, `flip`, `trim`, `border`.

  * Misc: `segment`, `onerror`.

  A comma between parentheses is part of its value, so a colour may be
  written `background=rgb(255,0,0)`, with or without escaped commas.

  Aliases normalise to the canonical key before dispatch. When a key is
  repeated the last one applies, as on Cloudflare, and the others are
  ignored, except that each `draw` adds a layer. Unknown
  keys return an `:unknown_option` error by default; pass `strict?: false` to
  log and ignore them. Drawing/overlays via the URL `draw=` grammar
  (`url(...)`, `width`, `height`, `fit`, `gravity`, `opacity`, `top`,
  `left`, `bottom`, `right`, `rotate`, `repeat`, `background`) are
  parsed into `Operations.Draw` layers.

  """

  alias Image.Plug.{Error, Pipeline}
  alias Image.Plug.Pipeline.Operations
  alias Image.Plug.Provider.Number

  require Logger

  @aliases %{
    "w" => "width",
    "h" => "height",
    "q" => "quality",
    "f" => "format",
    "g" => "gravity",
    "scq" => "slow-connection-quality",
    "face-zoom" => "zoom"
  }

  @named_quality %{
    "high" => 90,
    "medium-high" => 80,
    "medium-low" => 65,
    "low" => 50
  }

  @fit_atoms %{
    "aspect-crop" => :aspect_crop,
    "contain" => :contain,
    "cover" => :cover,
    "crop" => :crop,
    # Cloudflare documents that `pad` never enlarges the image, but the live
    # CDN enlarges it to fill the box (measured 2026-12-13).
    "pad" => :pad,
    "scale-down" => :scale_down,
    "scale-up" => :scale_up,
    "squeeze" => :squeeze
  }

  @format_atoms %{
    "auto" => :auto,
    "avif" => :avif,
    "webp" => :webp,
    "jpeg" => :jpeg,
    "baseline-jpeg" => :baseline_jpeg,
    "png" => :png,
    "json" => :json
  }

  @gravity_atoms %{
    "auto" => :auto,
    "face" => :face,
    "center" => :center,
    "centre" => :center,
    "left" => :west,
    "right" => :east,
    "top" => :north,
    "bottom" => :south,
    "north" => :north,
    "south" => :south,
    "east" => :east,
    "west" => :west,
    "northeast" => :north_east,
    "northwest" => :north_west,
    "southeast" => :south_east,
    "southwest" => :south_west
  }

  @flip_atoms %{
    "h" => :horizontal,
    "v" => :vertical,
    "hv" => :both,
    "vh" => :both
  }

  # One option. A comma between parentheses is part of the value, as in
  # `background=rgb(255,0,0)`.
  @entry_regex ~r/(?:[^,(]++|\([^()]*+\)|\()++/

  # The largest brightness, contrast, gamma or saturation.
  @strongest 255.0

  @metadata_atoms %{
    "copyright" => :copyright,
    "keep" => :keep,
    "none" => :none
  }

  # The fields of a `border` value. Cloudflare takes a border only in its
  # Workers binding, so this grammar is ours, and nothing outside it is read.
  @border_sides ["top", "right", "bottom", "left"]
  @border_keys ["color", "width" | @border_sides]

  # The first sub-entry of a `draw` layer, `url(<absolute-url>)`.
  @draw_url_re ~r/^url\((?<url>[^)]+)\)$/

  @doc """
  Parses an options string into a `Image.Plug.Pipeline`.

  ### Arguments

  * `options_string` is the comma-separated `<options>` segment from
    the request URL.

  * `parser_options` is a keyword list controlling parsing behaviour.

  ### Options

  * `:strict?` — if `true` (the default), unknown option keys produce
    `{:error, %Image.Plug.Error{tag: :unknown_option}}`. If `false`,
    unknown keys are logged and ignored.

  * `:default_format` — the output type when the string names no
    `format`. Defaults to `:auto`, as Cloudflare treats the images it
    hosts and their variants. `/cdn-cgi/image/` URLs use `:png_or_jpeg`.

  ### Returns

  * `{:ok, pipeline}` on success.

  * `{:error, %Image.Plug.Error{}}` on the first malformed entry.

  ### Example

      iex> alias Image.Plug.Provider.Cloudflare.Options
      iex> {:ok, pipeline} = Options.parse("width=200,fit=cover,format=webp", [])
      iex> [resize] = pipeline.operations
      iex> {resize.width, resize.fit}
      {200, :cover}
      iex> pipeline.output.type
      :webp

  """
  @spec parse(String.t(), keyword()) :: {:ok, Pipeline.t()} | {:error, Error.t()}
  def parse(options_string, parser_options \\ []) when is_binary(options_string) do
    strict? = Keyword.get(parser_options, :strict?, true)
    default_format = Keyword.get(parser_options, :default_format, :auto)

    options_string
    |> split_entries()
    |> reduce_entries(initial_output(default_format), strict?)
  end

  # `format=jpeg`, and a JPEG of any other format option, is progressive
  # from 150 × 150 pixels on the live CDN (measured 2026-12-13);
  # `format=baseline-jpeg` never is. An AVIF or WebP the request's `Accept`
  # header does not name, and `format=auto` when it names neither, is PNG
  # when the image has an alpha band and JPEG when it has none.
  defp initial_output(default_format) do
    %Operations.Format{
      type: default_format,
      progressive: {:above_pixels, 22_499},
      unaccepted: :png_or_jpeg
    }
  end

  defp split_entries("") do
    []
  end

  defp split_entries(options_string) do
    @entry_regex
    |> Regex.scan(options_string)
    |> Enum.map(fn [entry] -> split_kv(entry) end)
    |> keep_last()
  end

  # The last entry of a key, under either of its names, replaces the earlier
  # ones, which are not even checked (measured on the live CDN, 2026-12-12).
  # Each `draw` adds a layer: that grammar is image_plug's own.
  defp keep_last(entries) do
    entries
    |> Enum.with_index()
    |> Enum.reverse()
    |> Enum.uniq_by(&repeat_key/1)
    |> Enum.reverse()
    |> Enum.map(fn {entry, _index} -> entry end)
  end

  defp repeat_key({{"draw", _value}, index}) do
    {"draw", index}
  end

  defp repeat_key({{key, _value}, _index}) do
    key
  end

  defp split_kv(entry) do
    case String.split(entry, "=", parts: 2) do
      [key] -> {canonical_key(String.trim(key)), nil}
      [key, value] -> {canonical_key(String.trim(key)), String.trim(value)}
    end
  end

  defp reduce_entries(entries, output, strict?) do
    initial =
      {:ok,
       %{
         resize: nil,
         adjust: nil,
         output: output,
         on_error: nil,
         appended: []
       }}

    Enum.reduce_while(entries, initial, fn {key, value}, {:ok, acc} ->
      case apply_entry(key, value, acc, strict?) do
        {:ok, acc} -> {:cont, {:ok, acc}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> finalise()
  end

  defp finalise({:error, _} = error) do
    error
  end

  defp finalise({:ok, acc}) do
    pipeline =
      Pipeline.new(provider: Image.Plug.Provider.Cloudflare)
      |> Pipeline.put_output(acc.output)
      |> maybe_put_on_error(acc.on_error)
      |> append_in_canonical_order(pad_background(acc))

    {:ok, pipeline}
  end

  # `background` also colours the padding of `fit=pad`, white without it.
  defp pad_background(acc) do
    resize = Operations.Resize.put_background(acc.resize, background_color(acc))
    white_under_pad(%{acc | resize: opaque_in_jpeg(resize)})
  end

  # A `fit=pad` to a box puts the image on white, even where it adds no
  # padding, unless `background` says otherwise; with one side given it leaves
  # transparency as it is (measured on the live CDN, 2026-12-13).
  defp white_under_pad(%{resize: %Operations.Resize{width: width, height: height} = resize} = acc)
       when not is_nil(width) and not is_nil(height) do
    if Operations.Resize.pad?(resize) and is_nil(background_color(acc)) do
      white = %Operations.Background{color: "white", jpeg: :opaque}
      %{acc | appended: acc.appended ++ [white]}
    else
      acc
    end
  end

  defp white_under_pad(acc) do
    acc
  end

  defp opaque_in_jpeg(nil) do
    nil
  end

  defp opaque_in_jpeg(%Operations.Resize{} = resize) do
    %{resize | opaque_jpeg_padding?: Operations.Resize.pad?(resize)}
  end

  defp background_color(acc) do
    case find_one(acc.appended, Operations.Background) do
      %Operations.Background{color: color} -> color
      nil -> nil
    end
  end

  defp maybe_put_on_error(pipeline, nil) do
    pipeline
  end

  defp maybe_put_on_error(pipeline, on_error) do
    %{pipeline | on_error: on_error}
  end

  defp canonical_key(key) do
    Map.get(@aliases, key, key)
  end

  # Order matches Cloudflare's documented processing order:
  # rotate -> trim -> flip -> resize -> background -> border -> adjust
  # -> sharpen -> blur -> segment.
  defp append_in_canonical_order(pipeline, acc) do
    [
      find_one(acc.appended, Operations.Rotate),
      find_one(acc.appended, Operations.Trim),
      find_one(acc.appended, Operations.Flip),
      acc.resize,
      find_one(acc.appended, Operations.Background),
      find_one(acc.appended, Operations.Border),
      acc.adjust,
      find_one(acc.appended, Operations.Sharpen),
      find_one(acc.appended, Operations.Blur),
      find_one(acc.appended, Operations.Segment),
      find_one(acc.appended, Operations.Draw)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.reduce(pipeline, &Pipeline.append(&2, &1))
  end

  defp find_one(appended, module) do
    Enum.find(appended, fn operation -> operation.__struct__ == module end)
  end

  # Per-key parsers — one clause per option key. Each clause returns
  # `{:ok, acc}` or `{:error, %Error{}}`.

  # Resize family ----------------------------------------------------

  defp apply_entry("width", "auto", acc, _strict?) do
    {:ok,
     %{
       acc
       | resize: Map.put(ensure_resize(acc.resize), :width, :auto)
     }}
  end

  defp apply_entry("width", value, acc, _strict?) do
    with {:ok, integer} <- parse_side("width", value) do
      {:ok,
       %{
         acc
         | resize: Map.put(ensure_resize(acc.resize), :width, integer)
       }}
    end
  end

  defp apply_entry("height", value, acc, _strict?) do
    with {:ok, integer} <- parse_side("height", value) do
      {:ok,
       %{
         acc
         | resize: Map.put(ensure_resize(acc.resize), :height, integer)
       }}
    end
  end

  defp apply_entry("fit", value, acc, _strict?) do
    case Map.fetch(@fit_atoms, value) do
      {:ok, atom} ->
        {:ok,
         %{
           acc
           | resize: Map.put(ensure_resize(acc.resize), :fit, atom)
         }}

      :error ->
        {:error, invalid("fit", value)}
    end
  end

  defp apply_entry("gravity", value, acc, _strict?) do
    with {:ok, gravity} <- parse_gravity(value) do
      {:ok,
       %{
         acc
         | resize: Map.put(ensure_resize(acc.resize), :gravity, gravity)
       }}
    end
  end

  defp apply_entry("dpr", value, acc, _strict?) do
    with {:ok, dpr} <- parse_density(value) do
      resize =
        Map.put(ensure_resize(acc.resize), :dpr, dpr)

      output = %{acc.output | dpr: dpr}
      {:ok, %{acc | resize: resize, output: output}}
    end
  end

  defp apply_entry("zoom", value, acc, _strict?) do
    with {:ok, float} <- parse_non_neg_float("zoom", value) do
      {:ok,
       %{
         acc
         | resize: Map.put(ensure_resize(acc.resize), :face_zoom, float)
       }}
    end
  end

  # Output / format family -------------------------------------------

  defp apply_entry("quality", value, acc, _strict?) do
    with {:ok, quality} <- parse_quality(value) do
      {:ok, %{acc | output: %{acc.output | quality: quality}}}
    end
  end

  defp apply_entry("format", value, acc, _strict?) do
    case Map.fetch(@format_atoms, value) do
      {:ok, atom} -> {:ok, %{acc | output: %{acc.output | type: atom}}}
      :error -> {:error, invalid("format", value)}
    end
  end

  defp apply_entry("metadata", value, acc, _strict?) do
    case Map.fetch(@metadata_atoms, value) do
      {:ok, atom} -> {:ok, %{acc | output: %{acc.output | metadata: atom}}}
      :error -> {:error, invalid("metadata", value)}
    end
  end

  defp apply_entry("anim", "true", acc, _strict?) do
    {:ok, %{acc | output: %{acc.output | anim?: true}}}
  end

  defp apply_entry("anim", "false", acc, _strict?) do
    {:ok, %{acc | output: %{acc.output | anim?: false}}}
  end

  defp apply_entry("anim", value, _acc, _strict?) do
    {:error, invalid("anim", value)}
  end

  defp apply_entry("compression", "fast", acc, _strict?) do
    {:ok, %{acc | output: %{acc.output | compression: :fast}}}
  end

  defp apply_entry("compression", value, _acc, _strict?) do
    {:error, invalid("compression", value)}
  end

  defp apply_entry("slow-connection-quality", value, acc, _strict?) do
    with {:ok, quality} <- parse_quality(value) do
      {:ok, %{acc | output: %{acc.output | scq_quality: quality}}}
    end
  end

  defp apply_entry("onerror", "redirect", acc, _strict?) do
    {:ok, %{acc | on_error: :fallback_to_source}}
  end

  defp apply_entry("onerror", value, _acc, _strict?) do
    {:error, invalid("onerror", value)}
  end

  # Effects family ---------------------------------------------------

  defp apply_entry("background", value, acc, _strict?) when is_binary(value) and value != "" do
    with {:ok, color} <- valid_color("background", value) do
      operation = %Operations.Background{color: color, jpeg: :opaque}
      {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}
    end
  end

  defp apply_entry("background", value, _acc, _strict?) do
    {:error, invalid("background", value)}
  end

  defp apply_entry("blur", value, acc, _strict?) do
    with {:ok, float} <- parse_effect("blur", value, 0.0) do
      sigma = blur_to_sigma(float)
      operation = %Operations.Blur{sigma: sigma}
      {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}
    end
  end

  defp apply_entry("sharpen", value, acc, _strict?) do
    with {:ok, float} <- parse_effect("sharpen", value, 0.0) do
      operation = %Operations.Sharpen{
        method: :unsharp_mask,
        average: :box,
        amount: min(float, 10.0)
      }

      {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}
    end
  end

  defp apply_entry("brightness", value, acc, _strict?) do
    put_strength(acc, :brightness, value, "brightness")
  end

  defp apply_entry("contrast", value, acc, _strict?) do
    put_strength(acc, :contrast, value, "contrast")
  end

  defp apply_entry("gamma", value, acc, _strict?) do
    put_strength(acc, :gamma, value, "gamma")
  end

  defp apply_entry("saturation", value, acc, _strict?) do
    put_strength(acc, :saturation, value, "saturation")
  end

  # Geometry family --------------------------------------------------

  defp apply_entry("rotate", value, acc, _strict?) do
    with {:ok, angle} <- parse_pos_integer("rotate", value) do
      if rem(angle, 90) == 0 do
        # Cloudflare rotates before resizing, so `width` and `height`
        # refer to the rotated image.
        operation = %Operations.Rotate{angle: angle, before_resize: true}
        {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}
      else
        {:error, invalid("rotate", value)}
      end
    end
  end

  defp apply_entry("flip", value, acc, _strict?) do
    case Map.fetch(@flip_atoms, value) do
      {:ok, direction} ->
        # Cloudflare flips before rotating and resizing.
        operation = %Operations.Flip{direction: direction, before_resize: true}
        {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}

      :error ->
        {:error, invalid("flip", value)}
    end
  end

  defp apply_entry("trim", value, acc, _strict?) do
    with {:ok, operation} <- parse_trim(value) do
      {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}
    end
  end

  # An empty border is ignored, as on the live CDN.
  defp apply_entry("border", "", acc, _strict?) do
    {:ok, acc}
  end

  defp apply_entry("border", value, acc, _strict?) do
    with {:ok, operation} <- parse_border(value) do
      {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}
    end
  end

  defp apply_entry("segment", "foreground", acc, _strict?) do
    operation = %Operations.Segment{kind: :foreground}
    {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}
  end

  defp apply_entry("segment", value, _acc, _strict?) do
    {:error, invalid("segment", value)}
  end

  defp apply_entry("draw", value, acc, _strict?) when is_binary(value) do
    with {:ok, layer} <- parse_draw_layer(value) do
      {:ok, %{acc | appended: append_draw_layer(acc.appended, layer)}}
    end
  end

  defp apply_entry("draw", value, _acc, _strict?) do
    {:error, invalid("draw", value)}
  end

  # Unknown keys -----------------------------------------------------

  defp apply_entry(key, _value, acc, false) do
    Logger.debug(fn -> "image_plug: ignoring unknown Cloudflare option #{inspect(key)}" end)
    {:ok, acc}
  end

  defp apply_entry(key, value, _acc, true) do
    {:error,
     Error.new(:unknown_option, "unknown Cloudflare option key",
       details: %{key: key, value: value}
     )}
  end

  defp invalid(key, value) do
    Error.new(:invalid_option, "invalid value for Cloudflare option",
      details: %{key: key, value: value}
    )
  end

  # Cloudflare drops the fraction of a side, before it applies `dpr`.
  defp parse_side(key, value) when is_binary(value) do
    case Number.parse(value) do
      {:ok, number} when number >= 1 -> {:ok, trunc(number)}
      _ -> {:error, invalid(key, value)}
    end
  end

  defp parse_side(key, value) do
    {:error, invalid(key, value)}
  end

  # Cloudflare keeps `dpr` between 1 and 3. No number is 1.
  defp parse_density("") do
    {:ok, 1}
  end

  defp parse_density(value) when is_binary(value) do
    number = plain_number(value)

    case Number.parse(number) do
      {:ok, number} ->
        {:ok, min(max(number, 1), 3)}

      :error ->
        {:error, invalid("dpr", value)}
    end
  end

  defp parse_density(value) do
    {:error, invalid("dpr", value)}
  end

  defp parse_pos_integer(key, value) when is_binary(value) do
    case Number.parse_integer(value) do
      {integer, ""} when integer > 0 -> {:ok, integer}
      _ -> {:error, invalid(key, value)}
    end
  end

  defp parse_pos_integer(key, value) do
    {:error, invalid(key, value)}
  end

  defp parse_non_neg_integer(key, value) when is_binary(value) do
    case Number.parse_integer(value) do
      {integer, ""} when integer >= 0 -> {:ok, integer}
      _ -> {:error, invalid(key, value)}
    end
  end

  defp parse_non_neg_integer(key, value) do
    {:error, invalid(key, value)}
  end

  defp parse_non_neg_float(key, value) when is_binary(value) do
    number = plain_number(value)

    case Number.parse_float(number) do
      {float, ""} when float >= 0.0 -> {:ok, float}
      _ -> {:error, invalid(key, value)}
    end
  end

  defp parse_non_neg_float(key, value) do
    {:error, invalid(key, value)}
  end

  # Cloudflare takes spaces around a number, and one that starts or ends
  # with its decimal point.
  defp plain_number(value) do
    trimmed = String.trim(value)
    started = Regex.replace(~r/\A(\+?)\.(?=\d)/, trimmed, "\\g{1}0.")
    Regex.replace(~r/(\d)\.\z/, started, "\\g{1}")
  end

  # Cloudflare's default `fit` is `scale-down`: within the requested
  # size, never enlarged.
  defp ensure_resize(nil) do
    %Operations.Resize{fit: :scale_down, rounding: :down}
  end

  defp ensure_resize(%Operations.Resize{} = resize) do
    resize
  end

  defp put_strength(acc, field, value, key) do
    with {:ok, strength} <- parse_strength(field, key, value) do
      adjust = acc.adjust || %Operations.Adjust{method: :encoded}
      {:ok, %{acc | adjust: Map.put(adjust, field, strength)}}
    end
  end

  # Cloudflare takes a multiplier up to 255. A 0 changes nothing, except
  # for the saturation.
  defp parse_strength(field, key, value) do
    with {:ok, float} <- parse_effect(key, value, 1.0) do
      strength(field, key, value, float)
    end
  end

  # An effect with no number, or with `NaN`, changes nothing on Cloudflare.
  defp parse_effect(key, value, unchanged) when is_binary(value) do
    if String.trim(value) in ["", "NaN"] do
      {:ok, unchanged}
    else
      parse_non_neg_float(key, value)
    end
  end

  defp parse_effect(key, value, _unchanged) do
    {:error, invalid(key, value)}
  end

  defp strength(_field, key, value, float) when float > @strongest do
    {:error, invalid(key, value)}
  end

  defp strength(:saturation, _key, _value, float) do
    {:ok, float}
  end

  defp strength(_field, _key, _value, float) when float == 0.0 do
    {:ok, 1.0}
  end

  defp strength(_field, _key, _value, float) do
    {:ok, float}
  end

  defp replace_or_append(appended, %module{} = operation) do
    case Enum.find_index(appended, fn existing -> existing.__struct__ == module end) do
      nil -> appended ++ [operation]
      index -> List.replace_at(appended, index, operation)
    end
  end

  defp parse_quality(value) do
    case Map.fetch(@named_quality, value) do
      {:ok, integer} ->
        {:ok, integer}

      :error ->
        with {:ok, integer} <- parse_pos_integer("quality", value) do
          if integer in 1..100 do
            {:ok, integer}
          else
            {:error, invalid("quality", value)}
          end
        end
    end
  end

  defp parse_gravity(value) do
    case Map.fetch(@gravity_atoms, value) do
      {:ok, atom} ->
        {:ok, atom}

      :error ->
        parse_xy_gravity(value)
    end
  end

  defp parse_xy_gravity(value) do
    case String.split(value, "x", parts: 2) do
      [x_str, y_str] -> xy_gravity(parse_unit_float(x_str), parse_unit_float(y_str), value)
      _ -> {:error, invalid("gravity", value)}
    end
  end

  defp xy_gravity({:ok, x}, {:ok, y}, _value)
       when x >= 0.0 and x <= 1.0 and y >= 0.0 and y <= 1.0 do
    {:ok, {:xy, x, y}}
  end

  defp xy_gravity(_x, _y, value) do
    {:error, invalid("gravity", value)}
  end

  defp parse_unit_float(value) do
    case Number.parse_float(value) do
      {float, ""} -> {:ok, float}
      _ -> :error
    end
  end

  # `blur=N`, N in 0..250, is a triangular kernel of radius N, with N
  # rounded to a whole pixel (measured on the live CDN, 2026-12-12).
  # `Image.blur/2` has the same spread at sigma sqrt(N(N + 2)) / 2,
  # which is close to N / 2 except for a small N.
  defp blur_to_sigma(value) do
    radius =
      value
      |> min(250)
      |> round()

    :math.sqrt(radius * (radius + 2)) / 2
  end

  # `trim=border` triggers auto-detect; otherwise expect
  # `trim=top;right;bottom;left`.
  defp parse_trim("border") do
    {:ok, %Operations.Trim{mode: :border}}
  end

  defp parse_trim(value) when is_binary(value) do
    case String.split(value, ";") do
      [t, r, b, l] -> explicit_trim(t, r, b, l, value)
      _ -> {:error, invalid("trim", value)}
    end
  end

  defp parse_trim(value) do
    {:error, invalid("trim", value)}
  end

  # A bad side reports the whole `trim` value.
  defp explicit_trim(t, r, b, l, value) do
    with {:ok, top} <- trim_side(t, value),
         {:ok, right} <- trim_side(r, value),
         {:ok, bottom} <- trim_side(b, value),
         {:ok, left} <- trim_side(l, value) do
      {:ok, %Operations.Trim{mode: :explicit, top: top, right: right, bottom: bottom, left: left}}
    end
  end

  defp trim_side(side, value) do
    case Number.parse_integer(side) do
      {integer, ""} when integer >= 0 -> {:ok, integer}
      _ -> {:error, invalid("trim", value)}
    end
  end

  # `border=color=#hex;width=N` or per-side: `border=color=#hex;top=N;...`.
  # Each field is given once, as `key=value`, and a width is not mixed with
  # sides: anything else is refused rather than read as no border.
  defp parse_border(value) when is_binary(value) do
    parts = String.split(value, ";", trim: true)

    with {:ok, fields} <- border_fields(parts, %{}, value),
         {:ok, color} <- valid_color("border", Map.get(fields, "color", "#000000")) do
      border_of(fields, color, value)
    end
  end

  defp parse_border(value) do
    {:error, invalid("border", value)}
  end

  defp border_fields([], fields, _value) do
    {:ok, fields}
  end

  defp border_fields([part | rest], fields, value) do
    case border_field(part) do
      {key, field} when key in @border_keys and not is_map_key(fields, key) ->
        border_fields(rest, Map.put(fields, key, field), value)

      _other ->
        {:error, invalid("border", value)}
    end
  end

  defp border_field(part) do
    case String.split(part, "=", parts: 2) do
      [key, field] -> {String.trim(key), String.trim(field)}
      [_without_value] -> :error
    end
  end

  defp border_of(fields, color, value) do
    sides = Map.take(fields, @border_sides)

    case {Map.get(fields, "width"), map_size(sides)} do
      {nil, 0} ->
        {:error, invalid("border", value)}

      {nil, _count} ->
        with {:ok, top} <- border_side(sides, "top"),
             {:ok, right} <- border_side(sides, "right"),
             {:ok, bottom} <- border_side(sides, "bottom"),
             {:ok, left} <- border_side(sides, "left") do
          {:ok,
           %Operations.Border{color: color, top: top, right: right, bottom: bottom, left: left}}
        end

      {width_value, 0} ->
        with {:ok, width} <- parse_non_neg_integer("border", width_value) do
          {:ok,
           %Operations.Border{color: color, top: width, right: width, bottom: width, left: width}}
        end

      {_width_value, _count} ->
        {:error, invalid("border", value)}
    end
  end

  defp valid_color(key, color) do
    case Color.new(color) do
      {:ok, _color} -> {:ok, color}
      {:error, _reason} -> {:error, invalid(key, color)}
    end
  end

  defp border_side(sides, side) do
    case Map.get(sides, side) do
      nil -> {:ok, 0}
      value -> parse_non_neg_integer("border", value)
    end
  end

  # ---------- draw= sub-grammar ----------
  #
  # `draw=url(<absolute-url>);width=N;height=N;fit=...;gravity=...;
  #         opacity=0.5;repeat=true|x|y;top=N;right=N;bottom=N;left=N;
  #         background=#hex;rotate=90`
  #
  # The first sub-entry must be `url(<absolute-url>)`. Remaining
  # sub-entries are `key=value` pairs separated by `;`.

  defp parse_draw_layer(value) do
    parts = String.split(value, ";", trim: true)

    with {:ok, url, rest} <- take_draw_url(parts),
         {:ok, source} <- Image.Plug.Source.url(url),
         {:ok, fields} <- parse_draw_fields(rest) do
      build_draw_layer(source, fields)
    end
  end

  defp take_draw_url([first | rest]) when is_binary(first) do
    case Regex.named_captures(@draw_url_re, first) do
      %{"url" => url} -> {:ok, url, rest}
      _ -> {:error, invalid("draw", "missing url(...)")}
    end
  end

  defp take_draw_url([]) do
    {:error, invalid("draw", "empty")}
  end

  defp parse_draw_fields(parts) do
    Enum.reduce_while(parts, {:ok, %{}}, fn entry, {:ok, acc} ->
      case String.split(entry, "=", parts: 2) do
        [k, v] -> {:cont, {:ok, Map.put(acc, k, v)}}
        _ -> {:halt, {:error, invalid("draw", entry)}}
      end
    end)
  end

  defp build_draw_layer(source, fields) do
    with {:ok, width} <- optional_pos_int(fields, "width"),
         {:ok, height} <- optional_pos_int(fields, "height"),
         {:ok, fit} <- optional_atom(fields, "fit", @fit_atoms, :scale_down),
         {:ok, gravity} <- optional_gravity(fields, "gravity", :center),
         {:ok, opacity} <- optional_unit_float(fields, "opacity", 1.0),
         {:ok, repeat} <- optional_repeat(fields, "repeat"),
         {:ok, top} <- optional_pos_int(fields, "top"),
         {:ok, right} <- optional_pos_int(fields, "right"),
         {:ok, bottom} <- optional_pos_int(fields, "bottom"),
         {:ok, left} <- optional_pos_int(fields, "left"),
         {:ok, rotate} <- optional_rotate(fields, "rotate"),
         {:ok, background} <- optional_color(fields, "background"),
         :ok <- validate_position(top, bottom, left, right) do
      position =
        if Enum.any?([top, bottom, left, right], &(&1 != nil)) do
          {:offset, [top: top, right: right, bottom: bottom, left: left]}
        else
          nil
        end

      {:ok,
       %Operations.Draw.Layer{
         source: source,
         width: width,
         height: height,
         fit: fit,
         gravity: gravity,
         opacity: opacity,
         repeat: repeat,
         position: position,
         background: background,
         rotate: rotate
       }}
    end
  end

  defp optional_pos_int(fields, key) do
    case Map.fetch(fields, key) do
      :error -> {:ok, nil}
      {:ok, value} -> parse_pos_integer("draw.#{key}", value)
    end
  end

  defp optional_color(fields, key) do
    case Map.fetch(fields, key) do
      :error -> {:ok, nil}
      {:ok, value} -> valid_color("draw.#{key}", value)
    end
  end

  defp optional_atom(fields, key, atoms_map, default) do
    case Map.fetch(fields, key) do
      :error ->
        {:ok, default}

      {:ok, value} ->
        case Map.fetch(atoms_map, value) do
          {:ok, atom} -> {:ok, atom}
          :error -> {:error, invalid("draw.#{key}", value)}
        end
    end
  end

  defp optional_gravity(fields, key, default) do
    case Map.fetch(fields, key) do
      :error -> {:ok, default}
      {:ok, value} -> parse_gravity(value)
    end
  end

  defp optional_unit_float(fields, key, default) do
    case Map.fetch(fields, key) do
      :error ->
        {:ok, default}

      {:ok, value} ->
        case parse_unit_float(value) do
          {:ok, float} when float >= 0.0 and float <= 1.0 -> {:ok, float}
          _ -> {:error, invalid("draw.#{key}", value)}
        end
    end
  end

  defp optional_repeat(fields, key) do
    case Map.fetch(fields, key) do
      :error -> {:ok, false}
      {:ok, "true"} -> {:ok, true}
      {:ok, "false"} -> {:ok, false}
      {:ok, "x"} -> {:ok, :x}
      {:ok, "y"} -> {:ok, :y}
      {:ok, value} -> {:error, invalid("draw.#{key}", value)}
    end
  end

  defp optional_rotate(fields, key) do
    case Map.fetch(fields, key) do
      :error ->
        {:ok, 0}

      {:ok, value} ->
        with {:ok, angle} <- parse_pos_integer("draw.#{key}", value) do
          if angle in [90, 180, 270] do
            {:ok, angle}
          else
            {:error, invalid("draw.#{key}", value)}
          end
        end
    end
  end

  defp validate_position(top, bottom, _left, _right)
       when not is_nil(top) and not is_nil(bottom) do
    {:error, invalid("draw", "top and bottom may not both be set")}
  end

  defp validate_position(_top, _bottom, left, right)
       when not is_nil(left) and not is_nil(right) do
    {:error, invalid("draw", "left and right may not both be set")}
  end

  defp validate_position(_top, _bottom, _left, _right) do
    :ok
  end

  defp append_draw_layer(appended, %Operations.Draw.Layer{} = layer) do
    case Enum.find_index(appended, fn operation -> operation.__struct__ == Operations.Draw end) do
      nil ->
        appended ++ [%Operations.Draw{layers: [layer]}]

      index ->
        existing = Enum.at(appended, index)
        List.replace_at(appended, index, %{existing | layers: existing.layers ++ [layer]})
    end
  end
end
