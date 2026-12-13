defmodule Image.Plug.Provider.ImageKit.Options do
  @moduledoc """
  Parses an [ImageKit transform string](https://imagekit.io/docs/transformations)
  into a canonical `Image.Plug.Pipeline`.

  ImageKit's transform vocabulary is medium-sized (~50 keys). This parser
  implements the common subset that maps cleanly onto the canonical
  IR:

  * Sizing: `w`, `h`, `dpr`, `c` (crop strategy), `cm` (crop mode), `fo` (focus =
    gravity), `x` / `y` (top-left of the crop, in resized pixels with
    `maintain_ratio` and original pixels with `extract`), `xc` / `yc`
    (centre of the crop, in the same pixels).

  * Output: `q`, `f`.

  * Effects: `bg` (background), `bl` (blur), `o` (opacity), `e-sharpen`,
    `e-contrast`, `e-grayscale`, `e-usm` (unsharp mask).

  * Geometry: `rt` (rotate by any angle; `rt-N<n>` is counter-clockwise), `b` (border
    `b-<W>-<color>`), `t` (trim edges matching the corner colour), `fl`
    (flip), `r` (round the corners).

  * Layers: `l-image,i-<path>,…,l-end`, with transforms of its own, a
    position, and layers in it. Of several in a stage the last is drawn.
    See `Image.Plug.Provider.ImageKit.Layer`.

  * Overlays: `oi` (an extension: an image drawn in the centre).

  Chained transform stages (`tr:w-400,h-200,cm-extract:w-200`) arrive
  separated by `:`. Each stage is applied to the result of the one
  before: the pipeline holds the stages in order, separated by
  `Image.Plug.Pipeline.Operations.Stage`. Within a stage a rotation runs
  before the resize, as ImageKit's does. When a stage repeats a
  parameter, or an effect, the first one applies, as on ImageKit, and the
  others are ignored. Whatever their order in the URL, the effects of a
  stage are applied as ImageKit applies them: `e-grayscale`, `bl`,
  `e-sharpen`, `o`, the layer, `e-contrast`, `e-usm`, then `r`. A crop mode
  (`cm`) replaces a crop strategy (`c`) in the same stage. The output
  settings belong to the whole delivery, whichever stage carries them.

  ImageKit-only features that don't fit the canonical IR
  (`e-gradient`, AI tags) return an `:unsupported_option` error.

  """

  alias Image.Plug.{Error, Pipeline}
  alias Image.Plug.Pipeline.{Normaliser, Operations}
  alias Image.Plug.Provider.ImageKit.Layer
  alias Image.Plug.Provider.Number

  require Logger

  # ImageKit crop strategies (`c-`) and crop modes (`cm-`) → canonical
  # fit. ImageKit reads each value under its own key only: it ignores
  # `c-extract` or `cm-force`, so they are refused here.
  @crop_strategies %{
    "maintain_ratio" => :cover,
    "force" => :squeeze,
    "at_least" => :outside,
    "at_max" => :scale_down,
    "at_max_enlarge" => :contain
  }

  @crop_modes %{
    "extract" => :extract,
    "pad_extract" => :pad_extract,
    "pad_resize" => :pad
  }

  @fo_to_gravity %{
    "center" => :center,
    "centre" => :center,
    "top" => :north,
    "bottom" => :south,
    "left" => :west,
    "right" => :east,
    "top_left" => :north_west,
    "top_right" => :north_east,
    "bottom_left" => :south_west,
    "bottom_right" => :south_east,
    "auto" => :auto,
    "face" => :face,
    "custom" => :focalpoint,
    "xy_center" => :focalpoint
  }

  @f_to_atom %{
    "jpg" => :jpeg,
    "jpeg" => :jpeg,
    "png" => :png,
    "webp" => :webp,
    "avif" => :avif,
    "auto" => :auto
  }

  # The radius, sigma, amount and threshold of an `e-usm` that gives none
  # (measured on the live CDN, 2026-12-12).
  @usm_defaults [1, 1, 2, 0.004]

  @unsupported_effects %{
    "gradient" => "imagekit `e-gradient` is not implemented",
    "removedotbg" =>
      "imagekit `e-removedotbg` is a third-party AI background-removal call; not implemented",
    "bgremove" => "imagekit `e-bgremove` is an AI background-removal call; not implemented",
    "changebg" => "imagekit `e-changebg` is a generative-AI call; not implemented",
    "edit" => "imagekit `e-edit` is a generative-AI call; not implemented",
    "upscale" => "imagekit `e-upscale` is a model-driven super-resolution call; not implemented"
  }

  # The parameters of a layer that are not transforms of its image. A layer
  # has no format of its own, and ImageKit refuses one.
  # The densities ImageKit takes, from `dpr-` or a hint, and the request
  # headers that carry a hint, in the order the live CDN reads them.
  @min_dpr 0.1
  @max_dpr 5
  @hint_headers ["Sec-CH-DPR", "DPR"]

  # The quality with `Save-Data: on` where no `q-` gives one.
  @save_data_quality 50

  @layer_parameters ~w(i ie lx ly lxc lyc lap lfo lm f)

  @unsupported_layers ~w(text video subtitles subtitle raw)

  # A crop coordinate: whole pixels, or pixels with a fraction.
  @coordinate ~r/\A[0-9]+(\.[0-9]+)?\z/

  @flips %{"h" => :horizontal, "v" => :vertical, "h_v" => :both}

  # What a bare `e-shadow`, and each component it leaves out, takes.
  @shadow_defaults %{color: [0, 0, 0], opacity: 0.5, sigma: 5.0, dx: 0, dy: 10}

  @unsupported_keys %{
    "ot" => "imagekit overlay-text (`ot-`) is not implemented",
    "obg" => "imagekit overlay-background (`obg-`) is not implemented",
    "n" => "imagekit named transformation (`n-`) is a server-side alias not modelled by the IR"
  }

  @doc """
  Parses an ImageKit transform string into an `Image.Plug.Pipeline`.

  ### Arguments

  * `transform_string` is the transform string emitted by
    `Image.Plug.Provider.ImageKit.URL`: comma-separated entries, with
    chained stages separated by `:`.

  * `parser_options` is a keyword list of options.

  ### Options

  * `:strict?` — when `true`, the default, an unknown key returns an
    `:unknown_option` error; when `false` it is logged and ignored.

  * `:client_dpr` is the device pixel ratio the client sent as a hint,
    the value of its `Sec-CH-DPR` or `DPR` request header, or `nil`, the
    default, when it sent none. `dpr-auto` is that ratio when it is from
    0.1 to 5, and is ignored otherwise. The pipeline then varies on both
    headers.

  * `:save_data` is the value of the request's `Save-Data` header, or
    `nil`, the default. `on`, in any case, makes the quality 50 when no
    `q-` gives one, and the pipeline varies on `Save-Data` whenever none
    does.

  ### Returns

  * `{:ok, pipeline}` on success.

  * `{:error, %Image.Plug.Error{}}` on the first malformed entry.

  ### Example

      iex> alias Image.Plug.Provider.ImageKit.Options
      iex> {:ok, pipeline} = Options.parse("w-200,cm-extract,f-webp,q-80")
      iex> [resize] = pipeline.operations
      iex> {resize.width, resize.fit}
      {200, :extract}
      iex> pipeline.output.type
      :webp

  """
  @spec parse(String.t(), keyword()) :: {:ok, Pipeline.t()} | {:error, Error.t()}
  def parse(transform_string, parser_options \\ []) when is_binary(transform_string) do
    strict? = Keyword.get(parser_options, :strict?, true)
    client_dpr = Keyword.get(parser_options, :client_dpr)
    save_data = Keyword.get(parser_options, :save_data)

    with {:ok, stages} <- Layer.split(transform_string),
         entries = split_entries(stages),
         resolved = Enum.map(entries, &resolve_dpr(&1, client_dpr)),
         {:ok, pipeline} <- reduce_entries(resolved, strict?) do
      pipeline =
        pipeline
        |> vary_on_hints(entries)
        |> save_data(entries, save_data)
        |> palette_png()

      {:ok, pipeline}
    end
  end

  # The live CDN writes a PNG as a palette unless `lo-true` is given, with
  # fewer colours at a lower quality. libvips' palette quality is not the
  # CDN's: this one gives about the CDN's number of colours on photographs,
  # from 25 at `q-10` to 256 at `q-80` or above (measured 2026-12-13).
  defp palette_png(%Pipeline{output: output} = pipeline) do
    output = %{
      output
      | lossy: palette_unless_lossless(output.lossy),
        palette_quality: palette_quality(output.quality)
    }

    %{pipeline | output: output}
  end

  defp palette_unless_lossless(nil) do
    true
  end

  defp palette_unless_lossless(lossy) do
    lossy
  end

  defp palette_quality(quality) do
    curve = round(:math.pow(quality, 2.5) / 1025)
    Enum.max([curve, round(quality / 4), 1])
  end

  # With `Save-Data: on` the live CDN writes quality 50 where no `q-` gives
  # one, and it varies on `Save-Data` (measured 2026-12-13).
  defp save_data(pipeline, entries, save_data) do
    if List.keymember?(entries, "q", 0) do
      pipeline
    else
      vary = pipeline.vary ++ ["Save-Data"]
      saving_data(%{pipeline | vary: vary}, saving_data?(save_data))
    end
  end

  defp saving_data(pipeline, true) do
    %{pipeline | output: %{pipeline.output | quality: @save_data_quality}}
  end

  defp saving_data(pipeline, false) do
    pipeline
  end

  defp saving_data?(value) when is_binary(value) do
    String.downcase(String.trim(value)) == "on"
  end

  defp saving_data?(_value) do
    false
  end

  defp resolve_dpr({"dpr", "auto", stage}, client_dpr) do
    {"dpr", {:hint, client_dpr}, stage}
  end

  defp resolve_dpr(entry, _client_dpr) do
    entry
  end

  # Live varies only on the hint the request sent; varying on both keeps a
  # shared cache from serving one density to every client.
  defp vary_on_hints(pipeline, entries) do
    if Enum.any?(entries, &match?({"dpr", "auto", _stage}, &1)) do
      %{pipeline | vary: @hint_headers}
    else
      pipeline
    end
  end

  # Each entry carries the index of its stage.
  defp split_entries(stages) do
    stages
    |> Enum.with_index()
    |> Enum.flat_map(&stage_entries/1)
  end

  defp stage_entries({stage, index}) do
    stage
    |> keep_last_layer()
    |> Enum.map(fn entry ->
      {key, value} = parse_entry(entry)
      {key, value, index}
    end)
    |> Enum.uniq_by(&repeat_key/1)
    |> prefer_crop_mode()
  end

  # Of several layers in a stage ImageKit draws the last (measured on the
  # live CDN, 2026-12-12). Those in stages of their own are all drawn.
  defp keep_last_layer(stage) do
    {layers, entries} = Enum.split_with(stage, &match?({:layer, _type, _contents}, &1))
    entries ++ Enum.take(layers, -1)
  end

  # A crop mode (`cm-`) replaces the crop strategy (`c-`) of its stage,
  # whichever comes first, and the strategy is not even checked (measured
  # on the live CDN, 2026-12-12).
  defp prefer_crop_mode(entries) do
    if List.keymember?(entries, "cm", 0) do
      Enum.reject(entries, fn {key, _value, _index} -> key == "c" end)
    else
      entries
    end
  end

  # Within a stage the first entry of a key applies and the later ones are
  # ignored. Each effect is a key of its own (measured on the live CDN,
  # 2026-12-12).
  defp repeat_key({"e", value, _index}) do
    [effect | _arguments] = String.split(value, "-", parts: 2)
    {"e", effect}
  end

  defp repeat_key({key, _value, _index}) do
    key
  end

  # An entry is `<prefix>-<value>` where prefix is a short token.
  # `e-<name>[-<value>]` may also appear without a value
  # (`e-grayscale`).
  defp parse_entry({:layer, type, contents}) do
    {"l", {type, contents}}
  end

  defp parse_entry(entry) do
    case String.split(entry, "-", parts: 2) do
      [prefix, value] -> {prefix, value}
      [prefix] -> {prefix, ""}
    end
  end

  # Each stage is reduced on its own, carrying only the output settings
  # (`f-`, `q-`, `lo-`, `pr-`, `cs-`, `dpr-`), which belong to the whole
  # delivery.
  defp reduce_entries(entries, strict?) do
    entries
    |> Enum.chunk_by(fn {_key, _value, stage} -> stage end)
    |> reduce_stages(%Operations.Format{type: :auto, matte: "black"}, [], strict?)
  end

  defp reduce_stages([], output, stages, _strict?) do
    build_pipeline(output, Enum.reverse(stages))
  end

  defp reduce_stages([entries | rest], output, stages, strict?) do
    with {:ok, acc} <- reduce_stage(entries, output, strict?),
         {:ok, acc} <- apply_focal_point(apply_aspect_ratio(acc)) do
      reduce_stages(rest, acc.output, [acc | stages], strict?)
    end
  end

  defp reduce_stage(entries, output, strict?) do
    initial =
      {:ok,
       %{
         resize: nil,
         adjust: nil,
         unsharp_mask: nil,
         output: output,
         draw_layer: nil,
         appended: [],
         focal_point: %{x: nil, y: nil, xc: nil, yc: nil},
         aspect_ratio: nil
       }}

    Enum.reduce_while(entries, initial, fn {key, value, _stage}, {:ok, acc} ->
      case apply_entry(key, value, acc, strict?) do
        {:ok, acc} -> {:cont, {:ok, acc}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  # ImageKit rotates before it resizes within a stage, so a rotation
  # runs before the resize of its own stage, and after those of earlier
  # stages.
  defp order_rotation(acc) do
    corners = rotation_corners(find_one(acc.appended, Operations.Background))

    appended =
      Enum.map(acc.appended, fn
        %Operations.Rotate{} = rotate -> struct!(rotate, [{:before_resize, true} | corners])
        operation -> operation
      end)

    %{acc | appended: appended}
  end

  # The corners of an opaque image have the colour of `bg-`.
  defp rotation_corners(nil) do
    [jpeg_corners: "white"]
  end

  defp rotation_corners(%Operations.Background{color: color}) do
    [opaque_corners: color]
  end

  defp translucent?(color) do
    match?({:ok, %{alpha: alpha}} when is_number(alpha) and alpha < 1, Color.new(color))
  end

  # The stages run in order, separated by `Operations.Stage` boundaries, and
  # the groups each stage is applied in by boundaries with `group?: true`.
  defp build_pipeline(output, stages) do
    pipeline =
      Pipeline.new(provider: Image.Plug.Provider.ImageKit)
      |> Pipeline.put_output(output)

    pipeline =
      stages
      |> Enum.map(&translucent_fills(grey_fills(pad_background(order_rotation(&1)))))
      |> Enum.map(&bordered_rounding/1)
      |> Enum.map(&grouped/1)
      |> Enum.filter(&match?([_ | _], &1))
      |> Enum.intersperse([%Operations.Stage{}])
      |> Enum.concat()
      |> Enum.reduce(pipeline, &Pipeline.append(&2, &1))

    {:ok, pipeline}
  end

  defp grouped(acc) do
    acc
    |> stage_groups()
    |> Enum.filter(&match?([_ | _], &1))
    |> Enum.intersperse([%Operations.Stage{group?: true}])
    |> Enum.concat()
  end

  # `bg-` also colours the padding of `cm-pad_resize` and
  # `cm-pad_extract`. Without it the padding is white, or transparent on an
  # image with transparency (measured on the live CDN, 2026-12-12).
  defp pad_background(%{resize: nil} = acc) do
    acc
  end

  defp pad_background(acc) do
    resize = Operations.Resize.put_background(acc.resize, background_color(acc))
    %{acc | resize: %{resize | clear_padding?: Operations.Resize.pad?(resize)}}
  end

  defp background_color(acc) do
    case find_one(acc.appended, Operations.Background) do
      %Operations.Background{color: color} -> opaque_or_transparent(color)
      nil -> nil
    end
  end

  defp opaque_or_transparent(color) do
    if translucent?(color) do
      :transparent
    else
      color
    end
  end

  # ImageKit pads and frames an image after `e-grayscale`, in the luma of the
  # colour as it is stored, which is darker than the grey of the same colour
  # in the picture: red is 54 and not 127 (measured on the live CDN, 2026-12-12).
  defp grey_fills(%{adjust: nil} = acc) do
    acc
  end

  defp grey_fills(acc) do
    appended =
      Enum.map(acc.appended, fn
        %Operations.Border{color: color} = border -> %{border | color: luma(color)}
        %Operations.Rotate{} = rotate -> grey_corners(rotate, acc.resize)
        operation -> operation
      end)

    %{acc | appended: appended, resize: grey_padding(acc.resize)}
  end

  # ImageKit lays a translucent `bg-` behind an image with transparency at the
  # end, after `e-grayscale`, and colours what it adds to an opaque image
  # itself: the padding in the grey of the padding, and the corners of a
  # rotation, which it turns with the image premultiplied, in the colour
  # divided by its opacity. With `e-grayscale` and a turn that is not a
  # quarter, the grey of the padding is divided by its opacity too. `r-`
  # lays it behind any image, after the border (measured on the live CDN,
  # 2026-12-13).
  # With `b-`, `r-` cuts the bordered image back to the size the URL asked
  # for, from its top-left corner (measured on the live CDN, 2026-12-13).
  defp bordered_rounding(acc) do
    border = find_one(acc.appended, Operations.Border)
    sides = requested_sides(acc.resize)

    if is_nil(border) or is_nil(sides) do
      acc
    else
      cut = %{border: border.top, sides: sides}

      appended =
        Enum.map(acc.appended, fn
          %Operations.Rounded{} = rounded -> %{rounded | cut: cut}
          operation -> operation
        end)

      %{acc | appended: appended}
    end
  end

  defp requested_sides(%Operations.Resize{width: width, height: height}) do
    cond do
      is_nil(width) and is_nil(height) -> nil
      is_nil(height) -> :width
      is_nil(width) -> :height
      true -> :both
    end
  end

  defp requested_sides(nil) do
    nil
  end

  defp translucent_fills(acc) do
    rounded? = not is_nil(find_one(acc.appended, Operations.Rounded))
    tilted? = tilted?(find_one(acc.appended, Operations.Rotate))

    appended =
      Enum.map(acc.appended, fn
        %Operations.Rotate{opaque_corners: color} = rotate when is_binary(color) ->
          %{rotate | opaque_corners: unpremultiplied(color)}

        %Operations.Background{color: color} = background when not rounded? ->
          opaque_fill(background, color, acc.adjust, tilted?)

        operation ->
          operation
      end)

    %{acc | appended: appended}
  end

  defp opaque_fill(background, color, adjust, tilted?) do
    cond do
      not translucent?(color) -> background
      is_nil(adjust) -> %{background | opaque_fill: color}
      tilted? -> %{background | opaque_fill: unpremultiplied(luma(color))}
      true -> %{background | opaque_fill: luma(color)}
    end
  end

  defp tilted?(%Operations.Rotate{angle: angle}) do
    not (angle == trunc(angle) and rem(trunc(angle), 90) == 0)
  end

  defp tilted?(nil) do
    false
  end

  defp unpremultiplied(color) do
    case Color.new(color) do
      {:ok, %{r: red, g: green, b: blue, alpha: alpha}}
      when is_number(alpha) and alpha > 0 and alpha < 1 ->
        [red, green, blue] = Enum.map([red, green, blue], &min(&1 / alpha, 1.0))
        Color.to_hex!(%Color.SRGB{r: red, g: green, b: blue, alpha: alpha})

      _opaque_or_clear ->
        color
    end
  end

  # ImageKit rotates before it makes the image grey only when it also resizes it.
  defp grey_corners(%Operations.Rotate{opaque_corners: color} = rotate, nil)
       when is_binary(color) do
    %{rotate | opaque_corners: luma(color)}
  end

  defp grey_corners(rotate, _resize) do
    rotate
  end

  defp grey_padding(%Operations.Resize{background: color} = resize) when is_binary(color) do
    %{resize | background: luma(color)}
  end

  defp grey_padding(resize) do
    resize
  end

  defp luma(color) do
    case Color.new(color) do
      {:ok, %{r: red, g: green, b: blue, alpha: alpha}} ->
        grey = two_hex_digits(trunc((0.2126 * red + 0.7152 * green + 0.0722 * blue) * 255))
        "#" <> grey <> grey <> grey <> two_hex_digits(round((alpha || 1.0) * 255))

      {:error, _reason} ->
        color
    end
  end

  # When `ar-W-H` was specified along with exactly one of `w`/`h`,
  # derive the missing dimension from the ratio. When both are
  # already set, the user has been explicit; leave them alone.
  # When neither is set, `ar` alone is a no-operation (ImageKit's docs
  # say `ar` only takes effect with one of `w`/`h`).
  defp apply_aspect_ratio(%{aspect_ratio: nil} = acc) do
    acc
  end

  defp apply_aspect_ratio(%{aspect_ratio: {w_part, h_part}, resize: resize} = acc) do
    case resize do
      %Operations.Resize{width: w, height: nil} when is_number(w) ->
        derived = max(round(w * h_part / w_part), 1)
        %{acc | resize: %{resize | height: derived}}

      %Operations.Resize{width: nil, height: h} when is_number(h) ->
        derived = max(round(h * w_part / h_part), 1)
        %{acc | resize: %{resize | width: derived}}

      %Operations.Resize{width: {:relative, _, _}, height: nil} ->
        %{acc | resize: %{resize | height: {:ratio, h_part / w_part}}}

      %Operations.Resize{width: nil, height: {:relative, _, _}} ->
        %{acc | resize: %{resize | width: {:ratio, w_part / h_part}}}

      _ ->
        acc
    end
  end

  # ImageKit places a crop with `x`/`y`, its top-left corner, or `xc`/`yc`,
  # its centre: in the pixels of the resized image with `maintain_ratio`,
  # and of the original with `extract`, which does not resize.
  # `fo-custom` without them gives a centred crop: ImageKit would
  # use a focus area stored with the asset, which image_plug has not.
  defp apply_focal_point(%{resize: %Operations.Resize{} = resize} = acc) do
    resize = unpadded(resize, acc)

    with {:ok, placement} <- focal_gravity(acc.focal_point, resize.fit) do
      {:ok, %{acc | resize: placed(resize, placed_gravity(placement, resize.gravity))}}
    end
  end

  defp apply_focal_point(acc) do
    {:ok, acc}
  end

  # With `cm-pad_resize`, `fo-` says which edges the image is against, and
  # `x`/`y` and `xc`/`yc` say nothing (measured on the live CDN, 2026-12-12).
  defp placed(%Operations.Resize{fit: :pad} = resize, gravity) do
    %{Operations.Resize.place(resize) | gravity: gravity}
  end

  defp placed(resize, gravity) do
    %{resize | gravity: gravity}
  end

  # ImageKit does not pad an image that `b-` frames (measured on the live CDN,
  # 2026-12-12).
  defp unpadded(resize, acc) do
    case find_one(acc.appended, Operations.Border) do
      %Operations.Border{} -> unframed_padding(resize)
      nil -> resize
    end
  end

  defp unframed_padding(%Operations.Resize{fit: :pad} = resize) do
    %{resize | fit: :contain, gravity: :center}
  end

  defp unframed_padding(%Operations.Resize{fit: :pad_extract} = resize) do
    %{resize | fit: :extract}
  end

  defp unframed_padding(resize) do
    resize
  end

  defp placed_gravity(nil, :focalpoint) do
    :center
  end

  defp placed_gravity(nil, gravity) do
    gravity
  end

  defp placed_gravity(placement, _gravity) do
    placement
  end

  defp focal_gravity(%{x: nil, y: nil, xc: nil, yc: nil}, _fit) do
    {:ok, nil}
  end

  defp focal_gravity(%{x: nil, y: nil, xc: xc, yc: yc}, _fit) do
    {:ok, {:crop_center, xc || 0, yc || 0}}
  end

  # Each axis is placed on its own: by `x` or `y` where it is given, which
  # wins over `xc` or `yc`, by `xc` or `yc` otherwise, and from the edge
  # without either, so `x-10,yc-200` is `x-10,y-100` for a box 200 high
  # (measured on the live CDN, 2026-12-13).
  defp focal_gravity(%{x: x, y: y, xc: xc, yc: yc}, fit) do
    with {:ok, left} <- axis_offset(x, xc, fit),
         {:ok, top} <- axis_offset(y, yc, fit) do
      {:ok, {:crop_offset, left, top}}
    end
  end

  defp axis_offset(nil, nil, _fit) do
    {:ok, 0}
  end

  defp axis_offset(nil, centre, _fit) do
    {:ok, {:center, centre}}
  end

  # A corner with a fraction rounds half up where the crop does not resize,
  # and fails the request where it does, as on the live CDN (2026-12-13),
  # which serves the original then. The live CDN rounds a centre with a
  # fraction in either, and so does the interpreter.
  defp axis_offset(offset, _centre, :cover) when is_float(offset) do
    {:error,
     Error.new(:invalid_option, "x and y must be whole pixels in a crop that resizes",
       details: %{offset: offset}
     )}
  end

  defp axis_offset(offset, _centre, _fit) when is_float(offset) do
    {:ok, round(offset)}
  end

  defp axis_offset(offset, _centre, _fit) do
    {:ok, offset}
  end

  # The operations of a stage, in groups that run one after the other.
  #
  # Whatever the order in the URL, ImageKit applies grayscale, blur, sharpen
  # and opacity, draws the overlay, applies `e-contrast` and `e-usm`, which
  # change the overlay too, and then cuts the corners off (measured on the
  # live CDN, 2026-12-12). A new group starts wherever that is not the
  # canonical order.
  defp stage_groups(acc) do
    middle =
      compact([
        find_one(acc.appended, Operations.Blur),
        find_one(acc.appended, Operations.Sharpen),
        find_one(acc.appended, Operations.Opacity),
        acc.draw_layer
      ])

    last =
      compact([
        find_one(acc.appended, Operations.Equalize),
        acc.unsharp_mask,
        find_one(acc.appended, Operations.Rounded),
        last_fill(acc),
        find_one(acc.appended, Operations.DropShadow)
      ])

    {turns, start} = split_turns(stage_start(acc))
    [turns | in_groups(start, framed(acc, border_fill(acc)) ++ middle ++ last)]
  end

  # ImageKit trims an image after it has flipped and rotated it, where the
  # canonical order trims first.
  defp split_turns(operations) do
    if Enum.any?(operations, &is_struct(&1, Operations.Trim)) do
      Enum.split_with(operations, &turn?/1)
    else
      {[], operations}
    end
  end

  defp turn?(operation) do
    is_struct(operation, Operations.Flip) or is_struct(operation, Operations.Rotate)
  end

  defp in_groups(start, operations) do
    reached =
      start
      |> Enum.map(&Normaliser.position/1)
      |> Enum.max(fn -> 0 end)

    Enum.chunk_while(operations, {Enum.reverse(start), reached}, &add_to_group/2, fn {group,
                                                                                      _reached} ->
      {:cont, Enum.reverse(group), nil}
    end)
  end

  defp add_to_group(operation, {group, reached}) do
    position = Normaliser.position(operation)

    if position > reached do
      {:cont, {[operation | group], position}}
    else
      {:cont, Enum.reverse(group), {[operation], position}}
    end
  end

  # `bg-` colours the corners that `r-` cuts off as well. A translucent one is
  # filled in only here, as a second time would make it more opaque.
  defp last_fill(acc) do
    if find_one(acc.appended, Operations.Rounded) do
      find_one(acc.appended, Operations.Background)
    else
      nil
    end
  end

  # Without `r-`, a translucent `bg-` is laid behind the image after
  # `e-grayscale` and before the border, which it leaves as it is (measured
  # on the live CDN, 2026-12-13).
  defp border_fill(acc) do
    background = find_one(acc.appended, Operations.Background)

    if translucent_fill?(background) and is_nil(find_one(acc.appended, Operations.Rounded)) do
      background
    else
      nil
    end
  end

  defp first_fill(acc) do
    background = find_one(acc.appended, Operations.Background)

    if translucent_fill?(background) do
      nil
    else
      background
    end
  end

  defp translucent_fill?(%Operations.Background{color: color}) do
    translucent?(color)
  end

  defp translucent_fill?(nil) do
    false
  end

  defp stage_start(acc) do
    compact([
      find_one(acc.appended, Operations.Trim),
      find_one(acc.appended, Operations.Rotate),
      find_one(acc.appended, Operations.Flip),
      acc.resize,
      first_fill(acc)
      | framing(acc, border_fill(acc))
    ])
  end

  # The border and `e-grayscale`, which comes before a fill behind the border.
  defp framing(acc, nil) do
    [
      find_one(acc.appended, Operations.Border),
      acc.adjust,
      find_one(acc.appended, Operations.Enhance)
    ]
  end

  defp framing(acc, _fill) do
    [acc.adjust]
  end

  defp framed(_acc, nil) do
    []
  end

  defp framed(acc, fill) do
    compact([
      fill,
      find_one(acc.appended, Operations.Border),
      find_one(acc.appended, Operations.Enhance)
    ])
  end

  defp compact(operations) do
    Enum.reject(operations, &is_nil/1)
  end

  # A layer's own parameters, and the stages of its transforms. Layers are
  # trimmed by default: ImageKit trims one unless it has `t-false`.
  defp split_layer(stages) do
    entries = Enum.map(stages, fn stage -> Enum.split_with(stage, &layer_parameter?/1) end)

    own =
      entries
      |> Enum.flat_map(fn {own, _transforms} -> own end)
      |> Enum.map(&parse_entry/1)
      |> Enum.uniq_by(fn {key, _value} -> key end)
      |> Map.new()

    transforms = Enum.map(entries, fn {_own, transforms} -> transforms end)
    {own, trimmed(transforms)}
  end

  defp layer_parameter?({:layer, _type, _contents}) do
    false
  end

  defp layer_parameter?(entry) do
    {key, _value} = parse_entry(entry)
    key in @layer_parameters
  end

  defp trimmed([]) do
    [["t-true"]]
  end

  defp trimmed([first | rest]) do
    [first ++ ["t-true"] | rest]
  end

  defp check_layer_mode(%{"lm" => _mode}) do
    {:error, unsupported("lm", "imagekit layer modes (`lm-`) are not implemented")}
  end

  defp check_layer_mode(%{"f" => format}) do
    {:error, invalid("f", format)}
  end

  defp check_layer_mode(_parameters) do
    :ok
  end

  defp find_one(appended, module) do
    Enum.find(appended, fn operation -> operation.__struct__ == module end)
  end

  # ImageKit's default crop strategy is `maintain_ratio`: exactly the
  # requested size, cropping the excess.
  defp ensure_resize(nil) do
    %Operations.Resize{fit: :cover}
  end

  defp ensure_resize(%Operations.Resize{} = resize) do
    resize
  end

  # Degrees as an unsigned integer or decimal: ImageKit writes the sign
  # as an `N` prefix, never `-`.
  defp parse_unsigned_degrees(key, value) when is_binary(value) do
    case Number.parse_integer(value) do
      {integer, ""} when integer >= 0 -> {:ok, integer}
      _other -> parse_unsigned_decimal_degrees(key, value)
    end
  end

  defp parse_unsigned_decimal_degrees(key, value) do
    case Number.parse_float(value) do
      {float, ""} when float >= 0 -> {:ok, float}
      _other -> {:error, invalid(key, value)}
    end
  end

  defp replace_or_append(appended, %module{} = operation) do
    case Enum.find_index(appended, fn existing -> existing.__struct__ == module end) do
      nil -> appended ++ [operation]
      index -> List.replace_at(appended, index, operation)
    end
  end

  # ImageKit colours are a CSS name in lower case, or `RRGGBB` followed by
  # anything. Characters seven and eight of a colour that is hex digits
  # throughout, eight or more of them, are its opacity as a decimal
  # percentage: `9A` is 9%, and one that starts with a letter is opaque.
  # Anything else is no colour (measured on the live CDN, 2026-12-13).
  defp image_kit_color(<<rgb::binary-size(6), rest::binary>> = value) do
    cond do
      not hex?(rgb) -> named_color(value)
      byte_size(rest) >= 2 and hex?(rest) -> {:ok, "#" <> rgb <> opacity_digits(rest)}
      true -> {:ok, "#" <> rgb}
    end
  end

  defp image_kit_color(value) do
    named_color(value)
  end

  defp opacity_digits(<<percent::binary-size(2), _rest::binary>>) do
    case Integer.parse(percent) do
      {percent, _letters} -> two_hex_digits(round(percent * 255 / 100))
      :error -> "FF"
    end
  end

  defp named_color(value) do
    if value != "transparent" and String.match?(value, ~r/\A[a-z]+\z/) and
         match?({:ok, _color}, Color.new(value)) do
      {:ok, value}
    else
      :error
    end
  end

  defp readable_color(value) do
    if well_formed_color?(value) do
      image_kit_color(value)
    else
      :error
    end
  end

  defp put_background(acc, {:ok, color}) do
    %{acc | appended: replace_or_append(acc.appended, %Operations.Background{color: color})}
  end

  defp put_background(acc, :error) do
    acc
  end

  defp border_parts(value) do
    cond do
      String.contains?(value, "_") -> String.split(value, "_", parts: 2)
      String.contains?(value, "-") -> String.split(value, "-", parts: 2)
      true -> [value]
    end
  end

  defp put_border(acc, [width, color]) do
    case Number.parse_integer(width) do
      {width, ""} when width >= 0 -> put_border(acc, width, color)
      _unread -> acc
    end
  end

  defp put_border(acc, _parts) do
    acc
  end

  defp put_border(acc, width, color) do
    if well_formed_color?(color) do
      operation = %Operations.Border{
        color: border_color(image_kit_color(color)),
        top: width,
        right: width,
        bottom: width,
        left: width
      }

      %{acc | appended: replace_or_append(acc.appended, operation)}
    else
      acc
    end
  end

  defp border_color({:ok, color}) do
    color
  end

  defp border_color(:error) do
    "#000000"
  end

  # A value with a separator in it leaves the option out.
  defp well_formed_color?(value) do
    value != "" and not String.contains?(value, ["-", "_"])
  end

  defp hex?(value) do
    String.match?(value, ~r/\A[0-9a-fA-F]+\z/)
  end

  defp two_hex_digits(value) do
    value
    |> Integer.to_string(16)
    |> String.pad_leading(2, "0")
  end

  defp invalid(key, value) do
    Error.new(:invalid_option, "invalid value for imagekit option",
      details: %{key: key, value: value}
    )
  end

  defp unsupported(key, message) do
    Error.new(:unsupported_option, message, details: %{key: key})
  end

  # A side below 1 is a fraction of the image's.
  defp parse_side(key, value) when is_binary(value) do
    case Number.parse(value) do
      {:ok, number} when number >= 1 -> {:ok, number}
      {:ok, number} when number > 0 -> {:ok, {:relative, number, :nearest}}
      _ -> {:error, invalid(key, value)}
    end
  end

  # ImageKit takes a density from 0.1 to 5, `.5` among them, and serves any
  # other number, negative ones too, as if there were no `dpr-`. A hint
  # that is not a number is ignored as well (measured on the live CDN,
  # 2026-12-13).
  defp parse_density({:hint, hint}) when is_binary(hint) do
    case density_number(String.trim(hint)) do
      {:ok, number} -> density_in_range(number)
      _other -> :ignore
    end
  end

  defp parse_density({:hint, _none}) do
    :ignore
  end

  defp parse_density(value) when is_binary(value) do
    case density_number(value) do
      {:ok, number} -> density_in_range(number)
      _other -> {:error, invalid("dpr", value)}
    end
  end

  defp density_number("-" <> number) do
    case density_number(number) do
      {:ok, number} -> {:ok, -number}
      error -> error
    end
  end

  defp density_number("." <> _fraction = value) do
    Number.parse("0" <> value)
  end

  defp density_number(value) do
    Number.parse(value)
  end

  defp density_in_range(number) when number >= @min_dpr and number <= @max_dpr do
    {:ok, number}
  end

  defp density_in_range(_number) do
    :ignore
  end

  defp parse_pos_integer(key, value) when is_binary(value) do
    case Number.parse_integer(value) do
      {integer, ""} when integer > 0 -> {:ok, integer}
      _ -> {:error, invalid(key, value)}
    end
  end

  defp parse_non_neg_number(key, value) when is_binary(value) do
    case Number.parse_float(value) do
      {number, ""} when number >= 0 -> {:ok, number}
      _ -> {:error, invalid(key, value)}
    end
  end

  # A level is whole, up to 10. Past that the live CDN sharpens as it does for
  # an `e-sharpen` without a level (measured 2026-12-12).
  defp sharpen_by_level(level) when level <= 10 do
    %Operations.Sharpen{sigma: level / 1, flat_amount: 1.0, jagged_amount: 2.0}
  end

  defp sharpen_by_level(_level) do
    mild_sharpen()
  end

  defp mild_sharpen do
    %Operations.Sharpen{method: :unsharp_mask, average: :box, amount: 0.375}
  end

  defp parse_usm_numbers("") do
    {:ok, []}
  end

  defp parse_usm_numbers(value) do
    value
    |> String.split("-")
    |> Enum.reduce_while({:ok, []}, fn part, {:ok, numbers} ->
      case parse_non_neg_number("e-usm", part) do
        {:ok, number} -> {:cont, {:ok, numbers ++ [number]}}
        {:error, _} -> {:halt, {:error, invalid("e-usm", value)}}
      end
    end)
  end

  # The live CDN's defaults, also for the arguments a URL leaves out.
  defp unsharp_mask(numbers, _value) when length(numbers) <= 4 do
    [radius, sigma, amount, threshold] = numbers ++ Enum.drop(@usm_defaults, length(numbers))
    {:ok, unsharp_mask_operation(radius, sigma, amount, threshold)}
  end

  defp unsharp_mask(_numbers, value) do
    {:error, invalid("e-usm", value)}
  end

  # A gaussian this narrow leaves every pixel as it is.
  defp unsharp_mask_operation(_radius, sigma, _amount, _threshold) when sigma < 0.01 do
    %Operations.Sharpen{method: :unsharp_mask, amount: 0.0}
  end

  # The CDN compares twice the difference with the threshold.
  defp unsharp_mask_operation(radius, sigma, amount, threshold) do
    %Operations.Sharpen{
      method: :unsharp_mask,
      radius: usm_radius(radius),
      sigma: min(sigma, 1000.0),
      amount: min(amount, 1000.0),
      threshold: min(threshold / 2, 1.0)
    }
  end

  # `0` is as far as the gaussian reaches. Anything else is whole pixels.
  defp usm_radius(radius) when radius == 0 do
    nil
  end

  defp usm_radius(radius) do
    radius
    |> trunc()
    |> max(1)
    |> min(4000)
  end

  defp parse_non_neg_integer(key, value) when is_binary(value) do
    case Number.parse_integer(value) do
      {integer, ""} when integer >= 0 -> {:ok, integer}
      _ -> {:error, invalid(key, value)}
    end
  end

  # Range-bounded integer parser. Returns `{:ok, n}` or `:error`
  # without wrapping in a typed error so callers can produce
  # context-specific messages.
  defp parse_int_in_range_value(value, range) when is_binary(value) do
    case Number.parse_integer(value) do
      {n, ""} ->
        if n in range do
          {:ok, n}
        else
          :error
        end

      _ ->
        :error
    end
  end

  defp parse_int_in_range_value(_value, _range) do
    :error
  end

  # Parses ImageKit's `e-shadow` parameter string. Format is
  # any combination of `bl-<n>` (blur radius), `st-<n>`
  # (strength / opacity 0..100), `x-<n>` (dx pixels),
  # `y-<n>` (dy pixels), `c-<hex>` (colour), separated by
  # underscores. Order is not significant; missing components
  # use the defaults from `%Operations.DropShadow{}`. A bare
  # `e-shadow` returns the default struct.
  defp parse_shadow_params("") do
    {:ok, @shadow_defaults}
  end

  defp parse_shadow_params(value) when is_binary(value) do
    pairs = parse_shadow_pairs(value)

    Enum.reduce_while(pairs, {:ok, @shadow_defaults}, fn {key, val}, {:ok, acc} ->
      case apply_shadow_pair(key, val, acc) do
        {:ok, _} = success -> {:cont, success}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  # Each component is `<key>-<value>`; the components are joined
  # by `_`. The negative-number-friendly split below drops empty
  # tokens introduced by ImageKit's `y--3` syntax (which means
  # "y = -3", not "y = (no value), then -3").
  defp parse_shadow_pairs(value) do
    value
    |> String.split("_", trim: true)
    |> Enum.map(fn token ->
      case String.split(token, "-", parts: 2) do
        [key, val] -> {key, val}
        [key] -> {key, ""}
      end
    end)
  end

  defp apply_shadow_pair("bl", val, acc) do
    case parse_int_in_range_value(val, 0..100) do
      {:ok, n} -> {:ok, %{acc | sigma: max(n / 2.0, 0.5)}}
      :error -> {:error, invalid("e-shadow:bl", val)}
    end
  end

  defp apply_shadow_pair("st", val, acc) do
    case parse_int_in_range_value(val, 0..100) do
      {:ok, n} -> {:ok, %{acc | opacity: n / 100.0}}
      :error -> {:error, invalid("e-shadow:st", val)}
    end
  end

  defp apply_shadow_pair("x", val, acc) do
    with {:ok, n} <- parse_shadow_offset("e-shadow:x", val) do
      {:ok, %{acc | dx: n}}
    end
  end

  defp apply_shadow_pair("y", val, acc) do
    with {:ok, n} <- parse_shadow_offset("e-shadow:y", val) do
      {:ok, %{acc | dy: n}}
    end
  end

  defp apply_shadow_pair("c", val, acc) do
    case Color.new(val) do
      {:ok, %Color.SRGB{r: r, g: g, b: b}} ->
        {:ok, %{acc | color: [round(r * 255), round(g * 255), round(b * 255)]}}

      _ ->
        {:error, invalid("e-shadow:c", val)}
    end
  end

  defp apply_shadow_pair(_key, _val, acc) do
    {:ok, acc}
  end

  # From -100 to 100. A negative offset is written `N5` or `-5`.
  defp parse_shadow_offset(key, "N" <> digits) do
    parse_shadow_offset(key, "-" <> digits)
  end

  defp parse_shadow_offset(key, value) do
    case parse_int_in_range_value(value, -100..100) do
      {:ok, offset} -> {:ok, offset}
      :error -> {:error, invalid(key, value)}
    end
  end

  # A coordinate is a number of pixels, which may have a fraction. One whose
  # fraction is zero is whole.
  defp parse_coordinate(key, value) do
    if Regex.match?(@coordinate, value) do
      coordinate_number(key, value)
    else
      {:error, invalid(key, value)}
    end
  end

  defp coordinate_number(key, value) do
    case Number.parse_float(value) do
      {number, ""} -> {:ok, whole_number(number)}
      _other -> {:error, invalid(key, value)}
    end
  end

  defp whole_number(number) do
    if number == trunc(number) do
      trunc(number)
    else
      number
    end
  end

  # ---------- per-key parsers ----------
  # Sizing -----------------------------------------------------------

  defp apply_entry("w", value, acc, _strict?) do
    with {:ok, side} <- parse_side("w", value) do
      {:ok,
       %{
         acc
         | resize: Map.put(ensure_resize(acc.resize), :width, side)
       }}
    end
  end

  defp apply_entry("h", value, acc, _strict?) do
    with {:ok, side} <- parse_side("h", value) do
      {:ok,
       %{
         acc
         | resize: Map.put(ensure_resize(acc.resize), :height, side)
       }}
    end
  end

  # ImageKit `ar-W-H` — sets the target aspect ratio. Only
  # takes effect when exactly one of `w`/`h` is also given.
  defp apply_entry("ar", value, acc, _strict?) do
    case String.split(value, "-", parts: 2) do
      [w_str, h_str] ->
        with {:ok, w_part} <- parse_pos_integer("ar", w_str),
             {:ok, h_part} <- parse_pos_integer("ar", h_str) do
          {:ok, %{acc | aspect_ratio: {w_part, h_part}}}
        end

      _ ->
        {:error, invalid("ar", value)}
    end
  end

  # ImageKit `z-<n>` — face-zoom factor in `[0.0, 1.0]`. Stored
  # on the IR's Resize operation (`face_zoom` field); the interpreter
  # does not yet act on it (matches Cloudflare's `face-zoom`
  # behaviour). Parsed so users with `z-` in URLs aren't
  # rejected.
  defp apply_entry("z", value, acc, _strict?) do
    case Number.parse_float(value) do
      {f, ""} when f >= 0.0 and f <= 1.0 ->
        resize =
          Map.put(ensure_resize(acc.resize), :face_zoom, f)

        {:ok, %{acc | resize: resize}}

      _ ->
        {:error, invalid("z", value)}
    end
  end

  defp apply_entry("dpr", value, acc, _strict?) do
    case parse_density(value) do
      {:ok, dpr} ->
        resize = Map.put(ensure_resize(acc.resize), :dpr, dpr)
        {:ok, %{acc | resize: resize, output: %{acc.output | dpr: dpr}}}

      :ignore ->
        {:ok, acc}

      {:error, _reason} = error ->
        error
    end
  end

  defp apply_entry("c", value, acc, _strict?) do
    apply_crop("c", @crop_strategies, value, acc)
  end

  defp apply_entry("cm", value, acc, _strict?) do
    apply_crop("cm", @crop_modes, value, acc)
  end

  defp apply_entry("fo", value, acc, _strict?) do
    case Map.fetch(@fo_to_gravity, value) do
      {:ok, gravity} ->
        {:ok,
         %{
           acc
           | resize: Map.put(ensure_resize(acc.resize), :gravity, gravity)
         }}

      :error ->
        {:error, invalid("fo", value)}
    end
  end

  defp apply_entry("x", value, acc, _strict?) do
    with {:ok, x} <- parse_coordinate("x", value) do
      {:ok, %{acc | focal_point: %{acc.focal_point | x: x}}}
    end
  end

  defp apply_entry("y", value, acc, _strict?) do
    with {:ok, y} <- parse_coordinate("y", value) do
      {:ok, %{acc | focal_point: %{acc.focal_point | y: y}}}
    end
  end

  defp apply_entry("xc", value, acc, _strict?) do
    with {:ok, xc} <- parse_coordinate("xc", value) do
      {:ok, %{acc | focal_point: %{acc.focal_point | xc: xc}}}
    end
  end

  defp apply_entry("yc", value, acc, _strict?) do
    with {:ok, yc} <- parse_coordinate("yc", value) do
      {:ok, %{acc | focal_point: %{acc.focal_point | yc: yc}}}
    end
  end

  # Output -----------------------------------------------------------

  defp apply_entry("q", value, acc, _strict?) do
    with {:ok, quality} <- parse_pos_integer("q", value) do
      if quality in 1..100 do
        {:ok, %{acc | output: %{acc.output | quality: quality}}}
      else
        {:error, invalid("q", value)}
      end
    end
  end

  # ImageKit ignores a format it does not encode, `f-gif` among them, and
  # any other value (measured on the live CDN, 2026-12-13).
  defp apply_entry("f", value, acc, _strict?) do
    case Map.fetch(@f_to_atom, value) do
      {:ok, atom} -> {:ok, %{acc | output: %{acc.output | type: atom}}}
      :error -> {:ok, acc}
    end
  end

  # Encoder flags ----------------------------------------------------
  #
  # ImageKit `lo-true` — lossless mode (WebP / AVIF / PNG only).
  defp apply_entry("lo", "true", acc, _strict?) do
    {:ok, %{acc | output: %{acc.output | lossy: false}}}
  end

  defp apply_entry("lo", "false", acc, _strict?) do
    {:ok, %{acc | output: %{acc.output | lossy: true}}}
  end

  defp apply_entry("lo", value, _acc, _strict?) do
    {:error, invalid("lo", value)}
  end

  # ImageKit `pr-true` — progressive JPEG.
  defp apply_entry("pr", "true", acc, _strict?) do
    {:ok, %{acc | output: %{acc.output | progressive: true}}}
  end

  defp apply_entry("pr", "false", acc, _strict?) do
    {:ok, %{acc | output: %{acc.output | progressive: false}}}
  end

  defp apply_entry("pr", value, _acc, _strict?) do
    {:error, invalid("pr", value)}
  end

  # Whether the response has a colour profile. It is in sRGB either way, which
  # needs none.
  defp apply_entry("cp", value, acc, _strict?) when value in ["true", "false"] do
    {:ok, acc}
  end

  # `cp-<n>` is an extension — chroma subsampling. `1` (4:1:1 / 4:2:0)
  # is the typical low-bandwidth setting; `0` selects libvips'
  # auto behaviour. Values `2`/`3` (4:2:2 / 4:4:4) collapse to
  # `:off` (force full chroma).
  defp apply_entry("cp", value, acc, _strict?) do
    case parse_int_in_range_value(value, 0..3) do
      {:ok, 0} ->
        {:ok, %{acc | output: %{acc.output | chroma_subsampling: :auto}}}

      {:ok, 1} ->
        {:ok, %{acc | output: %{acc.output | chroma_subsampling: :on}}}

      {:ok, _} ->
        {:ok, %{acc | output: %{acc.output | chroma_subsampling: :off}}}

      :error ->
        {:error, invalid("cp", value)}
    end
  end

  # Effects ----------------------------------------------------------

  # A `bg-` ImageKit cannot read is left out.
  defp apply_entry("bg", value, acc, _strict?) when is_binary(value) do
    {:ok, put_background(acc, readable_color(value))}
  end

  # `bl-<n>` is a blur of sigma `n`, in pixels of the resized image.
  # ImageKit renders 0 as 1 and anything over 100 as 100.
  defp apply_entry("bl", value, acc, _strict?) do
    with {:ok, radius} <- parse_non_neg_integer("bl", value) do
      operation = %Operations.Blur{sigma: min(max(radius, 1), 100) / 1}
      {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}
    end
  end

  defp apply_entry("e", value, acc, _strict?) when is_binary(value) do
    case String.split(value, "-", parts: 2) do
      [name] -> apply_effect(name, "", acc)
      [name, sub_value] -> apply_effect(name, sub_value, acc)
    end
  end

  # Geometry ---------------------------------------------------------

  # ImageKit rotates clockwise by any angle, and counter-clockwise when
  # the angle is written `N<degrees>`. The exposed corners are
  # transparent (white in a JPEG).
  # Every image is turned upright from its EXIF orientation before it is
  # transformed, so `rt-auto` asks for nothing more.
  defp apply_entry("rt", "auto", acc, _strict?) do
    {:ok, acc}
  end

  defp apply_entry("rt", "N" <> value, acc, _strict?) do
    with {:ok, degrees} <- parse_unsigned_degrees("rt", value) do
      operation = %Operations.Rotate{angle: Operations.Rotate.normalise_angle(-degrees)}
      {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}
    end
  end

  defp apply_entry("rt", value, acc, _strict?) do
    with {:ok, degrees} <- parse_unsigned_degrees("rt", value) do
      operation = %Operations.Rotate{angle: Operations.Rotate.normalise_angle(degrees)}
      {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}
    end
  end

  # A flip comes before the rotation and the crop.
  defp apply_entry("fl", value, acc, _strict?) do
    case Map.fetch(@flips, value) do
      {:ok, direction} ->
        operation = %Operations.Flip{direction: direction, before_resize: true}
        {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}

      :error ->
        {:error, invalid("fl", value)}
    end
  end

  defp apply_entry("r", "max", acc, _strict?) do
    {:ok,
     %{
       acc
       | appended:
           replace_or_append(acc.appended, %Operations.Rounded{radius: :max, circle: true})
     }}
  end

  defp apply_entry("r", value, acc, _strict?) do
    case parse_non_neg_integer("r", value) do
      {:ok, 0} ->
        {:ok, acc}

      {:ok, radius} ->
        {:ok,
         %{
           acc
           | appended:
               replace_or_append(acc.appended, %Operations.Rounded{radius: radius, circle: true})
         }}

      {:error, _} = error ->
        error
    end
  end

  defp apply_entry("o", value, acc, _strict?) do
    case Number.parse_integer(value) do
      {percent, ""} when percent in 0..100 ->
        operation = %Operations.Opacity{factor: percent / 100}
        {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}

      _other ->
        {:error, invalid("o", value)}
    end
  end

  # Either `b-<W>-<color>` (which our split-on-first-`-` lands as
  # `value = "<W>-<color>"`) or `b-<W>_<color>`. ImageKit leaves out a border
  # it cannot read, and draws one in a colour it cannot read black.
  defp apply_entry("b", value, acc, _strict?) do
    {:ok, put_border(acc, border_parts(value))}
  end

  # Overlays ---------------------------------------------------------

  defp apply_entry("oi", value, acc, _strict?) when is_binary(value) and value != "" do
    case Image.Plug.Source.path("/" <> value) do
      {:ok, source} ->
        layer = %Operations.Draw.Layer{source: source}
        {:ok, %{acc | draw_layer: %Operations.Draw{layers: [layer]}}}

      {:error, _} = error ->
        error
    end
  end

  # `l-image,i-<path>,…,l-end`. The transforms in a layer are a pipeline of
  # their own, run on the layer's image before it is placed.
  defp apply_entry("l", {"image", contents}, acc, strict?) do
    with {:ok, stages} <- Layer.split(contents),
         {parameters, transforms} = split_layer(stages),
         :ok <- check_layer_mode(parameters),
         {:ok, source} <- Layer.source(parameters),
         {:ok, position} <- Layer.position(parameters),
         {:ok, pipeline} <- reduce_entries(split_entries(transforms), strict?) do
      layer = %Operations.Draw.Layer{
        source: source,
        operations: pipeline.operations,
        position: position
      }

      {:ok, %{acc | draw_layer: %Operations.Draw{layers: [layer]}}}
    end
  end

  defp apply_entry("l", {type, _contents}, _acc, _strict?) when type in @unsupported_layers do
    {:error, unsupported("l", "imagekit `l-#{type}` layers are not implemented")}
  end

  defp apply_entry("l", {type, _contents}, _acc, _strict?) do
    {:error, invalid("l", type)}
  end

  # Trim -------------------------------------------------------------

  # `t-true` or `t-<1..99>` trims edges matching the corner colour.
  # Measured on the live CDN, the number is the largest per-channel
  # difference trimmed, and `t-true` trims as `t-10` does. `t-false`
  # turns trimming off.
  defp apply_entry("t", "true", acc, _strict?) do
    operation = %Operations.Trim{mode: :border, threshold: 10}
    {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}
  end

  defp apply_entry("t", "false", acc, _strict?) do
    {:ok, %{acc | appended: Enum.reject(acc.appended, &match?(%Operations.Trim{}, &1))}}
  end

  defp apply_entry("t", value, acc, _strict?) do
    case Number.parse_integer(value) do
      {threshold, ""} when threshold in 1..99 ->
        operation = %Operations.Trim{mode: :border, threshold: threshold}
        {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}

      _other ->
        {:error, invalid("t", value)}
    end
  end

  # Unsupported keys -------------------------------------------------

  defp apply_entry(key, _value, _acc, _strict?) when is_map_key(@unsupported_keys, key) do
    {:error, unsupported(key, Map.fetch!(@unsupported_keys, key))}
  end

  # Unknown keys -----------------------------------------------------

  defp apply_entry(key, _value, acc, false) do
    Logger.debug(fn -> "image_plug: ignoring unknown imagekit option #{inspect(key)}" end)
    {:ok, acc}
  end

  defp apply_entry(key, value, _acc, true) do
    {:error,
     Error.new(:unknown_option, "unknown imagekit option key", details: %{key: key, value: value})}
  end

  # ---------- helpers ----------

  defp apply_crop(key, fits, value, acc) do
    case Map.fetch(fits, value) do
      {:ok, fit} ->
        resize = ensure_resize(acc.resize)
        {:ok, %{acc | resize: %{resize | fit: fit}}}

      :error ->
        {:error, invalid(key, value)}
    end
  end

  defp apply_effect("sharpen", "", acc) do
    {:ok, %{acc | appended: replace_or_append(acc.appended, mild_sharpen())}}
  end

  defp apply_effect("sharpen", value, acc) do
    with {:ok, n} <- parse_non_neg_number("e-sharpen", value) do
      operation = sharpen_by_level(trunc(n))
      {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}
    end
  end

  # `e-usm-<radius>-<sigma>-<amount>-<threshold>`, each with a default.
  defp apply_effect("usm", value, acc) do
    with {:ok, numbers} <- parse_usm_numbers(value),
         {:ok, operation} <- unsharp_mask(numbers, value) do
      {:ok, %{acc | unsharp_mask: operation}}
    end
  end

  # A stretch of the lightness, whatever follows it, as on the live CDN
  # (measured 2026-12-12).
  defp apply_effect("contrast", _value, acc) do
    {:ok, %{acc | appended: replace_or_append(acc.appended, %Operations.Equalize{})}}
  end

  defp apply_effect(grayscale, _, acc) when grayscale in ~w(grayscale greyscale) do
    {:ok, %{acc | adjust: %Operations.Adjust{method: :encoded, saturation: 0.0}}}
  end

  # ImageKit `e-retouch` maps to `Image.enhance/2`. The hosted
  # version is ML-driven; we approximate.
  defp apply_effect("retouch", _value, acc) do
    operation = %Operations.Enhance{}
    {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}
  end

  # ImageKit `e-shadow` accepts an optional dash-separated tuple
  # of `bl-<blur>-st-<strength>-x-<dx>-y-<dy>-c-<hex>` (in any
  # order) per the ImageKit docs. Bare `e-shadow` uses sensible
  # defaults; missing components fall back to the same defaults.
  defp apply_effect("shadow", value, acc) do
    with {:ok, params} <- parse_shadow_params(value) do
      operation = %Operations.DropShadow{
        color: params.color,
        opacity: params.opacity,
        sigma: params.sigma,
        dx: params.dx,
        dy: params.dy
      }

      {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}
    end
  end

  defp apply_effect(name, _value, _acc) when is_map_key(@unsupported_effects, name) do
    {:error, unsupported("e-#{name}", Map.fetch!(@unsupported_effects, name))}
  end

  defp apply_effect(name, value, _acc) do
    {:error,
     Error.new(:unknown_option, "unknown imagekit effect",
       details: %{key: "e-#{name}", value: value}
     )}
  end
end
