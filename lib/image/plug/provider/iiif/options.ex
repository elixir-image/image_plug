defmodule Image.Plug.Provider.IIIF.Options do
  @moduledoc """
  Parses the four IIIF Image API 3.0 option segments
  (`region / size / rotation / quality.format`) into a canonical
  `Image.Plug.Pipeline`.

  Inverse of `Image.Components.URL.iiif/2`. Targets [Compliance Level
  2](https://iiif.io/api/image/3.0/compliance/) of the Image API 3.0
  specification.

  Built incrementally over Phases 3b–3d:

  * **3b** — region: `full` | `square` | `<x,y,w,h>` | `pct:<x,y,w,h>`.

  * **3c** — size: `max` | `^max` | `<w>,` | `,<h>` | `<w>,<h>` |
    `!<w>,<h>` | `pct:<n>` plus `^` upscale prefixes.

  * **3d** — rotation, quality, format.

  """

  alias Image.Plug.{Error, Pipeline}
  alias Image.Plug.Pipeline.Operations
  alias Image.Plug.Provider.IIIF.InfoJson
  alias Image.Plug.Provider.Number

  @qualities ~w(default color gray bitonal)

  @integer ~r/^\d+$/
  @decimal ~r/^\d+(\.\d+)?$/

  # The long names of two formats, taken as the IIIF names `jpg` and `tif`.
  @format_aliases %{"jpeg" => "jpg", "tiff" => "tif"}

  @doc """
  Parses the four IIIF option segments into a `Pipeline`.

  ### Arguments

  * `segments` is a `{region, size, rotation, quality_dot_format}`
    four-tuple of strings, exactly as produced by
    `Image.Plug.Provider.IIIF.URL.parse/2`.

  * `parser_options` is a keyword list, accepted for the provider
    interface. The IIIF parser takes no options: the Image API requires
    a malformed segment to be refused, so parsing is always strict.

  ### Returns

  * `{:ok, pipeline}` on success, or

  * `{:error, %Image.Plug.Error{}}` on the first malformed segment.

  ### Example

      iex> alias Image.Plug.Provider.IIIF.Options
      iex> {:ok, pipeline} = Options.parse({"full", "200,", "90", "default.png"})
      iex> Enum.map(pipeline.operations, & &1.__struct__)
      [Image.Plug.Pipeline.Operations.Resize, Image.Plug.Pipeline.Operations.Rotate]
      iex> pipeline.output.type
      :png

  """
  @spec parse({String.t(), String.t(), String.t(), String.t()}, keyword()) ::
          {:ok, Pipeline.t()} | {:error, Error.t()}
  def parse({region, size, rotation, quality_dot_format}, parser_options \\ [])
      when is_binary(region) and is_binary(size) and is_binary(rotation) and
             is_binary(quality_dot_format) and is_list(parser_options) do
    with {:ok, region_operation} <- parse_region(region),
         {:ok, resize_operation} <- parse_size(size),
         {:ok, rotation_operations} <- parse_rotation(rotation),
         {:ok, quality, format} <- parse_quality_dot_format(quality_dot_format) do
      operations =
        [
          region_operation,
          resize_operation | rotation_operations ++ quality_to_operations(quality)
        ]
        |> Enum.reject(&is_nil/1)

      output = format_to_output(format)

      {:ok, %Pipeline{operations: operations, output: output, provider: Image.Plug.Provider.IIIF}}
    end
  end

  # ── region ──────────────────────────────────────────────────────
  #
  # `full` — full image (no Crop operation).
  # `square` — the largest square, centred; its size depends on the
  #            image, so the interpreter places it.
  # `x,y,w,h` — pixel rectangle, non-negative integers.
  # `pct:x,y,w,h` — percentage rectangle, decimals.

  defp parse_region("full") do
    {:ok, nil}
  end

  defp parse_region("square") do
    {:ok, %Operations.Crop{units: :square}}
  end

  defp parse_region("pct:" <> rest) do
    case parse_four(rest, &parse_decimal/1) do
      {:ok, [x, y, w, h]} when w > 0 and h > 0 ->
        {:ok, %Operations.Crop{x: x, y: y, width: w, height: h, units: :percent}}

      _ ->
        {:error, invalid_region("pct:" <> rest)}
    end
  end

  defp parse_region(other) do
    case parse_four(other, &parse_integer/1) do
      {:ok, [x, y, w, h]} when w > 0 and h > 0 ->
        {:ok, %Operations.Crop{x: x, y: y, width: w, height: h, units: :pixels}}

      _ ->
        {:error, invalid_region(other)}
    end
  end

  # ── size ────────────────────────────────────────────────────────
  #
  # `max` / `^max`           — the largest size the server allows,
  #                             not beyond the region without `^`.
  # `w,`  / `^w,`            — width-only resize.
  # `,h`  / `^,h`            — height-only resize.
  # `w,h` / `^w,h`           — distort-fit (squeeze).
  # `!w,h`/ `^!w,h`          — fit-within (contain).
  # `pct:n`/ `^pct:n`        — percentage resize.
  #
  # The leading `^` permits upscaling — `Resize.upscale?: true`.
  # Without it, `upscale?: false`.

  defp parse_size("max") do
    {:ok, %Operations.Resize{largest?: true, upscale?: false}}
  end

  defp parse_size("^max") do
    {:ok, %Operations.Resize{largest?: true, upscale?: true}}
  end

  defp parse_size("^" <> rest) do
    parse_size_body(rest, true)
  end

  defp parse_size(other) do
    parse_size_body(other, false)
  end

  defp parse_size_body("pct:" <> n, upscale?) do
    case parse_decimal(n) do
      # Without `^`, n must not be greater than 100 (IIIF Image API
      # 3.0 §4.2).
      {:ok, pct} when pct > 0 and (upscale? or pct <= 100) ->
        {:ok, %Operations.Resize{size_pct: pct, upscale?: upscale?}}

      _ ->
        {:error, invalid_size("pct:" <> n)}
    end
  end

  defp parse_size_body("!" <> rest, upscale?) do
    with {:ok, w, h} <- parse_two_dims(rest, "!" <> rest) do
      {:ok, %Operations.Resize{width: w, height: h, fit: :contain, upscale?: upscale?}}
    end
  end

  defp parse_size_body(body, upscale?) do
    case String.split(body, ",", parts: 2) do
      ["", h_str] ->
        with {:ok, h} <- parse_dim(h_str, body) do
          {:ok, %Operations.Resize{height: h, upscale?: upscale?}}
        end

      [w_str, ""] ->
        with {:ok, w} <- parse_dim(w_str, body) do
          {:ok, %Operations.Resize{width: w, upscale?: upscale?}}
        end

      [_w_str, _h_str] ->
        with {:ok, w, h} <- parse_two_dims(body, body) do
          {:ok, %Operations.Resize{width: w, height: h, fit: :squeeze, upscale?: upscale?}}
        end

      _ ->
        {:error, invalid_size(body)}
    end
  end

  # `size` is the whole size parameter, named in the error.
  defp parse_two_dims(body, size) do
    case String.split(body, ",", parts: 2) do
      [w_str, h_str] -> parse_both_dims(w_str, h_str, size)
      _ -> {:error, invalid_size(size)}
    end
  end

  defp parse_both_dims(w_str, h_str, size) do
    with {:ok, w} <- parse_dim(w_str, size),
         {:ok, h} <- parse_dim(h_str, size) do
      {:ok, w, h}
    end
  end

  defp parse_dim(string, size) do
    case parse_integer(string) do
      {:ok, n} when n > 0 -> {:ok, n}
      _ -> {:error, invalid_size(size)}
    end
  end

  defp invalid_size(value) do
    Error.new(:malformed_url, "IIIF size segment is malformed",
      details: %{segment: "size", value: value}
    )
  end

  # ── rotation ────────────────────────────────────────────────────
  #
  # `0`..`360`, integer or fractional, clockwise. `!N` mirrors the image
  # and then rotates it by N. The normaliser rotates before it flips,
  # and a mirror followed by a rotation of N is a rotation of 360 - N
  # followed by the mirror.

  defp parse_rotation("!" <> angle) do
    with {:ok, rotation} <- parse_angle(angle) do
      {:ok, mirrored(rotation)}
    end
  end

  defp parse_rotation(angle) do
    parse_angle(angle)
  end

  defp mirrored([]) do
    [%Operations.Flip{direction: :horizontal}]
  end

  defp mirrored([%Operations.Rotate{angle: angle}]) do
    [%Operations.Rotate{angle: 360 - angle}, %Operations.Flip{direction: :horizontal}]
  end

  defp parse_angle("0") do
    {:ok, []}
  end

  defp parse_angle("0.0") do
    {:ok, []}
  end

  defp parse_angle(s) do
    case parse_decimal(s) do
      {:ok, n} when n <= 360 ->
        {:ok, [%Operations.Rotate{angle: rotation_value(n)}]}

      _ ->
        {:error,
         Error.new(:malformed_url, "IIIF rotation segment is malformed",
           details: %{segment: "rotation", value: s}
         )}
    end
  end

  # Integer-valued angles round-trip cleaner as integers. Float
  # angles with a fractional part stay as floats.
  defp rotation_value(n) when is_float(n) do
    if n == trunc(n) do
      trunc(n)
    else
      n
    end
  end

  # ── quality.format ──────────────────────────────────────────────

  defp parse_quality_dot_format(s) do
    formats = InfoJson.formats()

    case String.split(s, ".", parts: 2) do
      [quality, format] when quality in @qualities ->
        supported_format(quality, Map.get(@format_aliases, format, format), formats, s)

      _other ->
        {:error, invalid_quality_dot_format(s, formats)}
    end
  end

  defp supported_format(quality, format, formats, value) do
    if format in formats do
      {:ok, quality, format}
    else
      {:error, invalid_quality_dot_format(value, formats)}
    end
  end

  defp invalid_quality_dot_format(value, formats) do
    Error.new(:malformed_url, "IIIF quality.format segment is malformed",
      details: %{
        segment: "quality.format",
        value: value,
        allowed_qualities: @qualities,
        allowed_formats: formats
      }
    )
  end

  defp quality_to_operations("default") do
    []
  end

  defp quality_to_operations("color") do
    []
  end

  defp quality_to_operations("gray") do
    [%Operations.Adjust{saturation: 0.0}]
  end

  defp quality_to_operations("bitonal") do
    [%Operations.Threshold{}]
  end

  # The IIIF Image API serves still images, so an animated source gives its
  # first frame whatever the format.
  defp format_to_output("jpg") do
    %Operations.Format{type: :jpeg, anim?: false}
  end

  defp format_to_output("png") do
    %Operations.Format{type: :png, anim?: false}
  end

  defp format_to_output("gif") do
    %Operations.Format{type: :gif, anim?: false}
  end

  defp format_to_output("webp") do
    %Operations.Format{type: :webp, anim?: false}
  end

  defp format_to_output("tif") do
    %Operations.Format{type: :tiff, anim?: false}
  end

  defp format_to_output("jp2") do
    %Operations.Format{type: :jp2, anim?: false}
  end

  defp format_to_output("avif") do
    %Operations.Format{type: :avif, anim?: false}
  end

  defp parse_four(string, parse) do
    parsed =
      string
      |> String.split(",")
      |> Enum.map(parse)

    if match?([{:ok, _}, {:ok, _}, {:ok, _}, {:ok, _}], parsed) do
      {:ok, Enum.map(parsed, fn {:ok, n} -> n end)}
    else
      :error
    end
  end

  # The IIIF Image API takes pixel values as non-negative integers, and
  # percentages and angles as decimal digits with an optional `.` and
  # fraction: no sign and no exponent.
  defp parse_integer(string) do
    if Regex.match?(@integer, string) do
      to_integer(Number.parse_integer(string))
    else
      :error
    end
  end

  # A number too large to compute with does not parse.
  defp to_integer({number, ""}) do
    {:ok, number}
  end

  defp to_integer(_other) do
    :error
  end

  defp parse_decimal(string) do
    if Regex.match?(@decimal, string) do
      to_float(Number.parse_float(string))
    else
      :error
    end
  end

  # `Number.parse_float/1` keeps a number within what can be computed with.
  defp to_float({number, ""}) do
    {:ok, number}
  end

  defp to_float(_other) do
    :error
  end

  defp invalid_region(value) do
    Error.new(:malformed_url, "IIIF region segment is malformed",
      details: %{segment: "region", value: value}
    )
  end
end
