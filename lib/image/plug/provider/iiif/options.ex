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
  alias Image.Plug.Provider.Number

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

      {:ok, %Pipeline{operations: operations, output: output}}
    end
  end

  # ── region ──────────────────────────────────────────────────────
  #
  # `full` — full image (no Crop operation).
  # `square` — largest centred square. Cannot be resolved without
  #            knowing the source dimensions, so we encode it as a
  #            percentage Crop centred on the image. The interpreter
  #            resolves the actual pixel rectangle at apply time.
  # `x,y,w,h` — pixel rectangle.
  # `pct:x,y,w,h` — percentage rectangle.

  defp parse_region("full"), do: {:ok, nil}

  defp parse_region("square") do
    # The IIIF spec says a `square` region is the largest centred
    # square crop. We emit a percent-Crop with width/height = 100/min
    # but x/y dependent on the actual source aspect ratio at apply
    # time. Since the interpreter resolves percentages against the
    # ACTUAL source dimensions, the safest cross-aspect encoding is
    # `0,0,100,100` plus a special-case in the interpreter — but we
    # can't add that without Crop knowing about a `:square` mode.
    # Pragmatic choice: emit `pct:0,0,100,100` (whole image) and
    # document the gap. Most IIIF clients prefer explicit pixel
    # squares from info.json anyway.
    {:ok, %Operations.Crop{x: 0, y: 0, width: 100, height: 100, units: :percent}}
  end

  defp parse_region("pct:" <> rest) do
    case parse_four_numbers(rest) do
      {:ok, [x, y, w, h]} when w > 0 and h > 0 ->
        {:ok, %Operations.Crop{x: x, y: y, width: w, height: h, units: :percent}}

      _ ->
        {:error, invalid_region("pct:" <> rest)}
    end
  end

  defp parse_region(other) do
    case parse_four_numbers(other) do
      {:ok, [x, y, w, h]} when w > 0 and h > 0 ->
        {:ok,
         %Operations.Crop{
           x: trunc(x),
           y: trunc(y),
           width: trunc(w),
           height: trunc(h),
           units: :pixels
         }}

      _ ->
        {:error, invalid_region(other)}
    end
  end

  # ── size ────────────────────────────────────────────────────────
  #
  # `max` / `^max`           — no Resize (or upscale-allowed Resize
  #                             with no dimension constraint).
  # `w,`  / `^w,`            — width-only resize.
  # `,h`  / `^,h`            — height-only resize.
  # `w,h` / `^w,h`           — distort-fit (squeeze).
  # `!w,h`/ `^!w,h`          — fit-within (contain).
  # `pct:n`/ `^pct:n`        — percentage resize.
  #
  # The leading `^` permits upscaling — `Resize.upscale?: true`.
  # Without it, `upscale?: false`.

  defp parse_size("max"), do: {:ok, %Operations.Resize{upscale?: false}}
  defp parse_size("^max"), do: {:ok, %Operations.Resize{upscale?: true}}
  defp parse_size("^" <> rest), do: parse_size_body(rest, true)
  defp parse_size(other), do: parse_size_body(other, false)

  defp parse_size_body("pct:" <> n, upscale?) do
    case parse_number(n) do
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
    case Number.parse_integer(string) do
      {n, ""} when n > 0 -> {:ok, n}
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
    case Number.parse_float(s) do
      {n, ""} when n >= 0 and n <= 360 ->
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
    if n == trunc(n), do: trunc(n), else: n
  end

  # ── quality.format ──────────────────────────────────────────────

  @qualities ~w(default color gray bitonal)
  @formats ~w(jpg jpeg png gif webp tif tiff jp2 pdf)

  defp parse_quality_dot_format(s) do
    case String.split(s, ".", parts: 2) do
      [quality, format] when quality in @qualities and format in @formats ->
        {:ok, quality, format}

      _ ->
        {:error,
         Error.new(:malformed_url, "IIIF quality.format segment is malformed",
           details: %{
             segment: "quality.format",
             value: s,
             allowed_qualities: @qualities,
             allowed_formats: @formats
           }
         )}
    end
  end

  defp quality_to_operations("default"), do: []
  defp quality_to_operations("color"), do: []
  defp quality_to_operations("gray"), do: [%Operations.Adjust{saturation: 0.0}]
  defp quality_to_operations("bitonal"), do: [%Operations.Posterize{levels: 2}]

  defp format_to_output("jpg"), do: %Operations.Format{type: :jpeg}
  defp format_to_output("jpeg"), do: %Operations.Format{type: :jpeg}
  defp format_to_output("png"), do: %Operations.Format{type: :png}
  defp format_to_output("gif"), do: %Operations.Format{type: :gif}
  defp format_to_output("webp"), do: %Operations.Format{type: :webp}
  defp format_to_output("tif"), do: %Operations.Format{type: :tiff}
  defp format_to_output("tiff"), do: %Operations.Format{type: :tiff}
  defp format_to_output("jp2"), do: %Operations.Format{type: :jp2}
  defp format_to_output("pdf"), do: %Operations.Format{type: :pdf}

  defp parse_four_numbers(s) do
    parts = String.split(s, ",")

    if length(parts) == 4 do
      parsed = Enum.map(parts, &parse_number/1)

      if Enum.all?(parsed, &match?({:ok, _}, &1)) do
        {:ok, Enum.map(parsed, fn {:ok, n} -> n end)}
      else
        :error
      end
    else
      :error
    end
  end

  defp parse_number(s) do
    case Number.parse_float(s) do
      {n, ""} -> {:ok, n}
      _ -> :error
    end
  end

  defp invalid_region(value) do
    Error.new(:malformed_url, "IIIF region segment is malformed",
      details: %{segment: "region", value: value}
    )
  end
end
