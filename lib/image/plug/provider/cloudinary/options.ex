defmodule Image.Plug.Provider.Cloudinary.Options do
  @moduledoc """
  Parses a [Cloudinary transform string](https://cloudinary.com/documentation/transformation_reference)
  into a canonical `Image.Plug.Pipeline`.

  Cloudinary's transform vocabulary is large (~100+ keys). This parser
  implements the common subset that maps cleanly onto the canonical
  IR:

  * Sizing: `w_`, `h_`, `dpr_`, `c_` (crop mode), `g_` (gravity),
    `x_` / `y_` (the corner of a `c_crop` region, or a focal point with
    `g_xy_center`, the crop centred on it: integers are source pixels,
    decimals in 0..1 are relative to the image, which for a focal point
    is an image_plug extension). A `w_` or `h_` with a decimal point is
    relative to the image too.

  * Output: `q_`, `f_`.

  * Effects: `b_` (background), `e_blur:`, `e_sharpen:`,
    `e_brightness:`, `e_contrast:`, `e_saturation:`, `e_gamma:`.

  * Geometry: `a_` (rotate by any angle), `e_grayscale`, `bo_` (border `bo_<W>px_solid_<color>`),
    `e_trim[:<tolerance>][:<colour>]`.

  * Overlays: `l_<public-id>` (single-layer base form).

  Chained transform stages (`c_crop,w_400,h_400/c_scale,w_200`) arrive
  separated by `/`. Each stage is applied to the result of the one
  before: the pipeline holds the stages in order, separated by
  `Image.Plug.Pipeline.Operations.Stage`. Within a stage a rotation runs
  before the resize, as Cloudinary's does. When a stage repeats a
  parameter the last one applies, as on Cloudinary, and the others are
  ignored. All effects are one parameter, `e_`, so `e_sepia,e_blur:400`
  is the blur alone; `e_sepia/e_blur:400` is both. Flags (`fl_`) add up.
  The output settings
  (`f_`, `q_`, `fl_`, `dpr_`) belong to the whole delivery, whichever
  stage carries them.

  Cloudinary-only features that don't fit the canonical IR, such as named
  transformations (`t_<name>`) and conditions (`if_<predicate>`), return an
  `:unsupported_option` error so users learn early.

  """

  alias Image.Plug.{Error, Pipeline}
  alias Image.Plug.Pipeline.Operations
  alias Image.Plug.Provider.Number

  require Logger

  # The largest block of `e_pixelate:<n>`, in pixels (measured on the live
  # CDN, 2026-12-12).
  @largest_block 200

  # The longest side the live CDN serves: "Maximum image width/height is
  # 65500" (measured 2026-12-13).
  @max_side 65_500

  # A negative `w_` or `h_` until the stage is finished.
  @negative_side -1

  # The `e_trim` colours that Cloudinary reads as black, and the form of a
  # colour name.
  @black_trim_colors ["", "rgb", "hsl"]
  @color_name ~r/\A[A-Za-z]+\z/

  # The request headers that carry the client's device pixel ratio, in the
  # order the live CDN names them in `Vary`.
  @hint_headers ["DPR", "Sec-CH-DPR"]

  # A whole number with an optional minus sign, as `e_fade` takes it.
  @whole_number ~r/\A-?[0-9]+\z/

  # Cloudinary refuses a number written with a plus sign, as these keys and
  # the parameters of every effect but these take one (measured on the live
  # CDN, 2026-12-13). The effects read `+20` as 20.
  @plus_refused_keys ~w(w h a z)
  @plus_signed_effects ~w(contrast replace_color trim cartoonify)

  # Cloudinary `c_` modes → canonical fit. `c_crop` cuts the region out
  # of the original without resizing (`:extract`); `c_lfill` fills the
  # box but never enlarges (`:crop`).
  @c_to_fit %{
    "scale" => :squeeze,
    "fit" => :contain,
    "limit" => :scale_down,
    "mfit" => :scale_up,
    "fill" => :cover,
    "lfill" => :crop,
    "crop" => :extract,
    "thumb" => :cover,
    "pad" => :pad,
    "lpad" => :pad_scale_down,
    "mpad" => :pad_unscaled,
    "fill_pad" => :pad,
    "imagga_crop" => :cover,
    "imagga_scale" => :squeeze
  }

  @g_to_gravity %{
    "north" => :north,
    "north_east" => :north_east,
    "north_west" => :north_west,
    "south" => :south,
    "south_east" => :south_east,
    "south_west" => :south_west,
    "east" => :east,
    "west" => :west,
    "center" => :center,
    "centre" => :center,
    "xy_center" => :focalpoint
  }

  # `g_face` and `g_faces` fall back to north when no face is found, or to
  # what follows them: `north`, `center`, `xy_center`, or `auto` and its
  # qualifiers. North wins over the others and `auto` over all (measured on
  # the live CDN, 2026-12-13).
  @face_fallbacks ["", "face", "north", "center", "xy_center"]

  # What `g_auto` takes after it, in any order: an algorithm, a focal
  # gravity (a name such as `faces`, `dog` or `dog_avoid`, or one
  # `aoi_<x>_<y>_<width>_<height>` box), a thumb aggressiveness and
  # `thirds_0`. The names are not checked against Cloudinary's models,
  # which depend on the account; positions are refused, as live.
  @auto_name ~r/^[a-z][a-z0-9_-]*$/
  @auto_area ~r/^aoi_\d+_\d+_\d+_\d+$/
  @auto_digits ~r/^\d+$/
  @auto_refused ["custom", "centre", "xy_center" | Map.keys(@g_to_gravity)]

  # The gravities that say what to keep when the image is cropped, and the crop
  # modes that Cloudinary takes them with.
  @content_gravities [:auto, :face, :focalpoint]
  @content_crops ["crop", "fill", "lfill", "thumb", "fill_pad"]

  @f_to_atom %{
    "jpg" => :jpeg,
    "jpe" => :jpeg,
    "jpeg" => :jpeg,
    "png" => :png,
    "webp" => :webp,
    "avif" => :avif,
    "jxl" => :jxl,
    "gif" => :gif,
    "auto" => :auto
  }

  # Cloudinary's `cs_<value>` accepts a small set of named
  # colorspaces. Map them to the atoms `Image.to_colorspace/2`
  # accepts. `tinysrgb` is Cloudinary-specific (size-optimised
  # sRGB); we map to plain `:srgb` since the tinification is a
  # Cloudinary product layer, not a colorspace.
  @cs_to_target %{
    "srgb" => :srgb,
    "tinysrgb" => :srgb,
    "no_cmyk" => :srgb,
    "cmyk" => :cmyk
  }

  @unsupported_effects %{
    "redeye" => "cloudinary `e_redeye` is not implemented"
  }

  @unsupported_keys %{
    "t" =>
      "cloudinary named transformations (`t_<name>`) are server-side aliases not modelled by the IR",
    "u" => "cloudinary underlay `u_` is not implemented",
    "if" => "cloudinary conditional transforms (`if_...`) are not implemented",
    "vc" => "cloudinary video codec `vc_` is video-only",
    "ac" => "cloudinary audio codec `ac_` is video-only",
    "br" => "cloudinary bitrate `br_` is video-only"
  }

  # The levels of `q_auto`, and what each chroma of `q_` does to a JPEG.
  @auto_quality_levels ["", "best", "good", "eco", "low", "sensitive"]

  @chroma_subsampling %{"444" => :off, "420" => :on, "422" => :on, "440" => :on}

  # A colour is `rgb:` and hex digits, as Cloudinary writes it, hex digits
  # alone, with or without `#`, or a CSS name.
  defp cloudinary_color(key, "rgb:" <> hex = value) do
    if hex_color?(hex) do
      {:ok, "#" <> hex}
    else
      {:error, invalid(key, value)}
    end
  end

  defp cloudinary_color(key, value) do
    color = if(hex_color?(value), do: "#" <> value, else: value)

    case Color.new(color) do
      {:ok, _color} -> {:ok, color}
      {:error, _reason} -> {:error, invalid(key, value)}
    end
  end

  defp hex_color?(value) when byte_size(value) in [3, 4, 6, 8] do
    String.match?(value, ~r/^[0-9a-fA-F]+$/)
  end

  defp hex_color?(_value) do
    false
  end

  # Re-join consecutive `["rgb", "<hex>"]` pairs that an outer
  # colon-split has separated. `["rgb", "abcdef", "50", "rgb", "fedcba"]`
  # → `["rgb:abcdef", "50", "rgb:fedcba"]`.
  defp glue_rgb([]) do
    []
  end

  defp glue_rgb(["rgb", hex | rest]) do
    ["rgb:" <> hex | glue_rgb(rest)]
  end

  defp glue_rgb([head | rest]) do
    [head | glue_rgb(rest)]
  end

  @doc """
  Parses a Cloudinary transform string into an `Image.Plug.Pipeline`.

  ### Arguments

  * `transform_string` is the transform string emitted by
    `Image.Plug.Provider.Cloudinary.URL`: comma-separated entries, with
    chained stages separated by `/`.

  * `parser_options` is a keyword list of options.

  ### Options

  * `:strict?` — when `true`, the default, an unknown key returns an
    `:unknown_option` error; when `false` it is logged and ignored.

  * `:client_dpr` is the device pixel ratio the client sent as a hint,
    the value of its `Sec-CH-DPR` or `DPR` request header, or `nil`, the
    default, when it sent none. `dpr_auto` is that ratio rounded up to a
    whole number, and `1.0` without one or when it is not a positive
    number. The pipeline then varies on both headers.

  ### Returns

  * `{:ok, pipeline}` on success.

  * `{:error, %Image.Plug.Error{}}` on the first malformed entry.

  ### Example

      iex> alias Image.Plug.Provider.Cloudinary.Options
      iex> {:ok, pipeline} = Options.parse("w_200,c_fill,f_webp,q_80")
      iex> [resize] = pipeline.operations
      iex> {resize.width, resize.fit}
      {200, :cover}
      iex> pipeline.output.type
      :webp

  """
  @spec parse(String.t(), keyword()) :: {:ok, Pipeline.t()} | {:error, Error.t()}
  def parse(transform_string, parser_options \\ []) when is_binary(transform_string) do
    strict? = Keyword.get(parser_options, :strict?, true)
    automatic = automatic_dpr(Keyword.get(parser_options, :client_dpr))
    entries = split_entries(transform_string)
    resolved = Enum.map(entries, &resolve_dpr(&1, automatic))

    with {:ok, pipeline} <- reduce_entries(resolved, strict?) do
      {:ok, vary_on_hints(pipeline, entries)}
    end
  end

  # `dpr_auto` is the client's hint rounded up and read as a decimal `dpr_`:
  # `DPR: 1.37` is `dpr_2.0`, and no hint, or one that is not a positive
  # number, is `dpr_1.0`. `Sec-CH-DPR` wins over `DPR` (measured on the
  # live CDN, 2026-12-13).
  defp automatic_dpr(hint) when is_binary(hint) do
    case Number.parse(String.trim(hint)) do
      {:ok, ratio} when ratio > 0 -> "#{ceil(ratio)}.0"
      _other -> "1.0"
    end
  end

  defp automatic_dpr(_hint) do
    "1.0"
  end

  defp resolve_dpr({"dpr", "auto", stage}, automatic) do
    {"dpr", automatic, stage}
  end

  defp resolve_dpr(entry, _automatic) do
    entry
  end

  defp vary_on_hints(pipeline, entries) do
    if Enum.any?(entries, &match?({"dpr", "auto", _stage}, &1)) do
      %{pipeline | vary: @hint_headers}
    else
      pipeline
    end
  end

  defp split_entries("") do
    []
  end

  # Transform stages are separated by `/` (the URL's path segments); each entry
  # carries the index of its stage.
  defp split_entries(string) do
    string
    |> String.split("/", trim: true)
    |> Enum.with_index()
    |> Enum.flat_map(&stage_entries/1)
  end

  defp stage_entries({stage, index}) do
    stage
    |> String.split(",", trim: true)
    |> Enum.map(fn entry ->
      {key, value} = parse_entry(entry)
      {key, value, index}
    end)
    |> keep_last()
  end

  # Within a stage the last entry of a key replaces the earlier ones, which
  # are not even checked, and `e_` is one key whichever effect it names. Only
  # flags add up (measured on the live CDN, 2026-12-12).
  defp keep_last(entries) do
    entries
    |> Enum.reverse()
    |> Enum.uniq_by(&repeat_key/1)
    |> Enum.reverse()
  end

  defp repeat_key({"fl", value, _index}) do
    {"fl", value}
  end

  defp repeat_key({key, _value, _index}) do
    key
  end

  # An entry is `<prefix>_<value>` where prefix is a short letter
  # token. `e_<name>[:<value>]` is the only entry that can carry an
  # internal colon.
  defp parse_entry(entry) do
    case String.split(entry, "_", parts: 2) do
      [prefix, value] -> {prefix, value}
      [prefix] -> {prefix, ""}
    end
  end

  # Each stage is reduced on its own, carrying only the output settings
  # (`f_`, `q_`, `fl_`, `dpr_`), which belong to the whole delivery.
  defp reduce_entries(entries, strict?) do
    entries
    |> Enum.chunk_by(fn {_key, _value, stage} -> stage end)
    |> reduce_stages(initial_output(), [], strict?)
  end

  # A JPEG of more than 13,000 pixels is progressive on the live CDN
  # without `fl_progressive`, with `q_auto` or no `q_` (measured
  # 2026-12-13, where the account's default quality is automatic). A JPEG
  # samples its colour as a JPEG source does, and keeps it whole otherwise.
  # No side may be over 65,500 pixels, in any format. `f_auto` prefers JPEG
  # XL to AVIF and WebP when the `Accept` header names it, for photos and
  # transparent images alike, and never chooses it for an animation
  # (measured 2026-12-15).
  defp initial_output do
    %Operations.Format{
      type: :source,
      auto_types: [:jxl, :avif, :webp],
      color_profile: :keep,
      progressive: {:above_pixels, 13_000},
      chroma_subsampling: :source,
      max_side: @max_side
    }
  end

  defp parse_quality(value) do
    case String.split(value, ":") do
      ["auto" | rest] -> auto_quality(rest, value)
      [number] -> numeric_quality(number, nil, value)
      [number, chroma] -> numeric_quality(number, chroma, value)
      _other -> {:error, invalid("q", value)}
    end
  end

  # `q_auto` is content-aware on Cloudinary; we leave the encoder's quality,
  # and lean on its faster path.
  defp auto_quality([], _value) do
    {:ok, :auto, nil}
  end

  defp auto_quality([level], _value) when level in @auto_quality_levels do
    {:ok, :auto, nil}
  end

  defp auto_quality([level], value) do
    with_chroma(:auto, level, value)
  end

  defp auto_quality([level, chroma], value) when level in @auto_quality_levels do
    with_chroma(:auto, chroma, value)
  end

  defp auto_quality(_rest, value) do
    {:error, invalid("q", value)}
  end

  defp numeric_quality("-" <> number, chroma, value) do
    case Number.parse(number) do
      {:ok, _quality} -> with_chroma(100, chroma, value)
      _other -> {:error, invalid("q", value)}
    end
  end

  defp numeric_quality(number, chroma, value) do
    case Number.parse(number) do
      {:ok, quality} -> with_chroma(clamp_quality(quality), chroma, value)
      _other -> {:error, invalid("q", value)}
    end
  end

  # A fraction is dropped, and a value over 100 is 100.
  defp clamp_quality(quality) when quality > 100 do
    100
  end

  defp clamp_quality(quality) when quality < 1 do
    :source
  end

  defp clamp_quality(quality) do
    trunc(quality)
  end

  defp with_chroma(quality, nil, _value) do
    {:ok, quality, nil}
  end

  defp with_chroma(quality, chroma, value) do
    case Map.fetch(@chroma_subsampling, chroma) do
      {:ok, mode} -> {:ok, quality, mode}
      :error -> {:error, invalid("q", value)}
    end
  end

  defp put_quality(output, :auto) do
    %{output | compression: :fast}
  end

  # `q_0` keeps the source's quality, and writes a baseline JPEG as a
  # numeric `q_` does (measured on the live CDN, 2026-12-13).
  defp put_quality(output, :source) do
    %{output | progressive: numeric_quality_progressive(output.progressive)}
  end

  defp put_quality(output, quality) do
    %{output | quality: quality, progressive: numeric_quality_progressive(output.progressive)}
  end

  defp put_chroma(output, nil) do
    output
  end

  defp put_chroma(output, mode) do
    %{output | chroma_subsampling: mode}
  end

  # A numeric `q_` makes a baseline JPEG at any size on the live CDN,
  # unless `fl_progressive` chose otherwise (measured 2026-12-13).
  defp numeric_quality_progressive({:above_pixels, _limit}) do
    false
  end

  defp numeric_quality_progressive(progressive) do
    progressive
  end

  defp reduce_stages([], output, stages, _strict?) do
    build_pipeline(output, Enum.reverse(stages))
  end

  defp reduce_stages([entries | rest], output, stages, strict?) do
    with {:ok, acc} <- reduce_stage(entries, output, strict?),
         :ok <- check_gravity(acc),
         :ok <- check_sides(acc),
         {:ok, acc} <- place_face_fallback(relate_sides(acc)),
         {:ok, acc} <- place_image(acc) do
      reduce_stages(rest, acc.output, [acc | stages], strict?)
    end
  end

  defp reduce_stage(entries, output, strict?) do
    initial =
      {:ok,
       %{
         resize: nil,
         adjust: nil,
         output: output,
         dpr: nil,
         draw_layer: nil,
         appended: [],
         focal_point: %{x: nil, y: nil},
         crop: nil,
         gravity_given?: false
       }}

    Enum.reduce_while(entries, initial, fn {key, value, _stage}, {:ok, acc} ->
      case apply_entry(key, value, acc, strict?) do
        {:ok, acc} -> {:cont, {:ok, acc}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  # Cloudinary refuses a size with a gravity that its crop mode cannot use. An
  # overlay has no such rule, as its gravity says where it goes.
  defp check_gravity(%{draw_layer: nil, resize: %Operations.Resize{gravity: gravity}} = acc) do
    cond do
      not sized?(acc) ->
        :ok

      acc.crop == "fill_pad" and gravity != :auto ->
        {:error, gravity_error("c_fill_pad must be used with g_auto", acc)}

      gravity in @content_gravities and acc.crop not in @content_crops ->
        message =
          "g_auto, g_face and g_xy_center need c_crop, c_fill, c_lfill, c_thumb or c_fill_pad"

        {:error, gravity_error(message, acc)}

      true ->
        :ok
    end
  end

  defp check_gravity(_acc) do
    :ok
  end

  # A relative side under 0.01 is a pixel in `c_crop` and `c_scale`, and the
  # other modes refuse it (measured on the live CDN, 2026-12-13).
  defp check_sides(%{resize: %Operations.Resize{width: width, height: height}} = acc) do
    if acc.crop in [nil, "scale", "crop"] or not (zero_side?(width) or zero_side?(height)) do
      :ok
    else
      {:error, invalid("w", "0.0")}
    end
  end

  defp check_sides(_acc) do
    :ok
  end

  defp zero_side?({:relative, fraction, _rounding}) do
    fraction == 0
  end

  defp zero_side?(_side) do
    false
  end

  defp gravity_error(message, %{crop: crop, resize: resize}) do
    Error.new(:invalid_option, message, details: %{crop: crop, gravity: resize.gravity})
  end

  # When one side is relative to the image, the other is too: `w_0.5` is
  # half of both, and `w_0.5,h_1` half the width and the full height.
  defp relate_sides(
         %{resize: %Operations.Resize{width: nil, height: {:relative, _, _} = side}} = acc
       ) do
    put_in(acc.resize.width, side)
  end

  defp relate_sides(
         %{resize: %Operations.Resize{width: {:relative, _, _} = side, height: nil}} = acc
       ) do
    put_in(acc.resize.height, side)
  end

  defp relate_sides(%{resize: %Operations.Resize{width: width, height: {:relative, _, _}}} = acc)
       when is_integer(width) do
    put_in(acc.resize.width, {:relative, width, :down})
  end

  defp relate_sides(%{resize: %Operations.Resize{width: {:relative, _, _}, height: height}} = acc)
       when is_integer(height) do
    put_in(acc.resize.height, {:relative, height, :down})
  end

  defp relate_sides(acc) do
    acc
  end

  # Cloudinary rotates before it resizes within a stage, so a rotation
  # runs before the resize of its own stage, and after those of earlier
  # stages.
  defp order_rotation(acc) do
    appended =
      Enum.map(acc.appended, fn
        %Operations.Rotate{} = rotate -> %{rotate | before_resize: true}
        operation -> operation
      end)

    %{acc | appended: appended}
  end

  # The stages run in order, separated by `Operations.Stage` boundaries.
  defp build_pipeline(output, stages) do
    pipeline =
      Pipeline.new(provider: Image.Plug.Provider.Cloudinary)
      |> Pipeline.put_output(output)

    pipeline =
      stages
      |> Enum.zip(stage_scales(stages, output.dpr))
      |> Enum.map(fn {stage, scale} ->
        stage
        |> order_rotation()
        |> spread_background()
        |> finish_stage(scale)
        |> stage_operations()
      end)
      |> Enum.filter(&match?([_ | _], &1))
      |> Enum.intersperse([%Operations.Stage{}])
      |> Enum.concat()
      |> Enum.reduce(pipeline, &Pipeline.append(&2, &1))

    {:ok, pipeline}
  end

  # The pixel density of each stage, as Cloudinary applies it: a stage has its
  # own `dpr_`, or the delivery's from the last stage with a size on.
  defp stage_scales(stages, delivery_dpr) do
    indexed = Enum.with_index(stages)

    last_sized =
      Enum.reduce(indexed, 0, fn {stage, index}, last ->
        if(sized?(stage), do: index, else: last)
      end)

    Enum.map(indexed, fn {stage, index} ->
      stage_scale(stage, index >= last_sized, delivery_dpr)
    end)
  end

  defp stage_scale(%{dpr: dpr}, _delivered?, _delivery_dpr) when is_number(dpr) do
    dpr
  end

  defp stage_scale(_stage, true, delivery_dpr) do
    delivery_dpr
  end

  defp stage_scale(_stage, false, _delivery_dpr) do
    1
  end

  defp sized?(%{resize: %Operations.Resize{width: width, height: height}}) do
    not (is_nil(width) and is_nil(height))
  end

  defp sized?(_stage) do
    false
  end

  # The density scales the resize, the corners and the border.
  defp finish_stage(acc, dpr) do
    radius = corner_radius(acc, dpr)
    appended = Enum.map(acc.appended, &finish_operation(&1, acc.resize, radius, dpr))
    acc = %{acc | resize: one_pixel_sides(acc.resize, dpr)}

    resize =
      acc
      |> round_sides(dpr)
      |> scale_resize(dpr)
      |> round_box(acc.crop, dpr)

    %{acc | appended: appended, resize: resize}
  end

  # With a `dpr_` written as a decimal, even `dpr_1.0`, `c_fit` and `c_limit`
  # round each side of the box toward the image's own: `w_0.41,h_0.41` of
  # 864x576 is 355x237 at `dpr_1.0` and 354x236 at `dpr_1` (measured on the
  # live CDN, 2026-12-13).
  defp round_box(%Operations.Resize{} = resize, crop, dpr)
       when crop in ["fit", "limit"] and is_float(dpr) do
    %{resize | box_rounding: :toward_source}
  end

  defp round_box(resize, _crop, _dpr) do
    resize
  end

  defp finish_operation(%Operations.Rounded{} = rounded, _resize, radius, _dpr) do
    %{rounded | radius: radius}
  end

  # A border follows the corners that `r_` rounds, and its canvas of `b_` is
  # finished as `b_` is.
  defp finish_operation(%Operations.Border{background: nil} = border, _resize, radius, dpr) do
    %{scale_border(border, dpr) | radius: radius}
  end

  defp finish_operation(%Operations.Border{background: background} = border, resize, radius, dpr) do
    canvas = finish_operation(background, resize, radius, dpr)
    %{scale_border(border, dpr) | radius: radius, background: canvas}
  end

  # A padded resize uses `b_` for its padding. Otherwise it fills whatever is
  # still transparent at the end of the stage. In a JPEG the first is laid over
  # white, and the second only loses its opacity (measured on the live CDN,
  # 2026-12-12).
  defp finish_operation(
         %Operations.Background{} = background,
         %Operations.Resize{background: padding},
         _radius,
         _dpr
       )
       when is_binary(padding) do
    background
  end

  defp finish_operation(%Operations.Background{} = background, _resize, _radius, _dpr) do
    %{background | order: :last, jpeg: :drop_opacity}
  end

  defp finish_operation(%module{scale: scale} = operation, _resize, _radius, dpr)
       when module in [Operations.Pixelate, Operations.PixelateFaces] do
    %{operation | scale: scale_blocks(scale, dpr)}
  end

  defp finish_operation(operation, _resize, _radius, _dpr) do
    operation
  end

  # The density enlarges the blocks with the image, up to
  # `@largest_block` for a size the URL gives.
  defp scale_blocks({:auto, ratio}, dpr) do
    {:auto, ratio * dpr}
  end

  defp scale_blocks(:none, _dpr) do
    1.0
  end

  defp scale_blocks(block, dpr) do
    1 / min(block * dpr, @largest_block)
  end

  # The two sides of an axis are scaled together, and an odd pixel goes to
  # the left or top.
  defp scale_border(%Operations.Border{left: width} = border, dpr) do
    both = round(2 * width * dpr)
    far = div(both, 2)
    near = both - far

    %{border | left: near, top: near, right: far, bottom: far}
  end

  defp corner_radius(acc, dpr) do
    case find_one(acc.appended, Operations.Rounded) do
      %Operations.Rounded{radius: radius} when is_integer(radius) -> round(radius * dpr)
      %Operations.Rounded{radius: :max} -> :max
      nil -> nil
    end
  end

  # A relative side is rounded down, and to the nearest pixel when `dpr_`
  # scales it, even by 1 (measured on the live CDN, 2026-12-12).
  defp round_sides(%{resize: %Operations.Resize{} = resize, dpr: given}, dpr)
       when is_number(given) or dpr != 1 do
    %{resize | width: nearest(resize.width), height: nearest(resize.height)}
  end

  defp round_sides(%{resize: resize}, _dpr) do
    resize
  end

  defp nearest({:relative, fraction, _rounding}) do
    {:relative, fraction, :nearest}
  end

  defp nearest(side) do
    side
  end

  # Cloudinary keeps a negative side negative through the density and the
  # aspect of the image, and serves anything negative as one pixel: `w_-300`
  # and `h_-200` are 1x1, with `dpr_2.0` too, and `w_-300,h_200` is 1x200
  # (measured on the live CDN, 2026-12-13). The side is `1 / dpr`, which the
  # density makes one pixel, and so is a missing other side.
  defp one_pixel_sides(%Operations.Resize{width: width, height: height} = resize, dpr)
       when width == @negative_side or height == @negative_side do
    one_pixel = 1 / dpr

    %{
      resize
      | width: one_pixel_side(width, height, one_pixel),
        height: one_pixel_side(height, width, one_pixel)
    }
  end

  defp one_pixel_sides(resize, _dpr) do
    resize
  end

  defp one_pixel_side(@negative_side, _other, one_pixel) do
    one_pixel
  end

  defp one_pixel_side(nil, @negative_side, one_pixel) do
    one_pixel
  end

  defp one_pixel_side(side, _other, _one_pixel) do
    side
  end

  defp scale_resize(nil, _dpr) do
    nil
  end

  defp scale_resize(%Operations.Resize{} = resize, dpr) do
    %{resize | dpr: dpr}
  end

  # `b_` also colours the padding of `c_pad`, `c_lpad` and `c_mpad`, and the
  # corners that `a_` leaves around an opaque image, both before the effect of
  # the component. Without it Cloudinary pads with transparency, which the
  # encoder flattens onto white for a JPEG.
  defp spread_background(acc) do
    color = background_color(acc)

    %{
      acc
      | resize: Operations.Resize.put_background(acc.resize, color),
        appended: Enum.map(acc.appended, &colour_operation(&1, color))
    }
  end

  defp colour_operation(%Operations.Rotate{} = rotate, color) when is_binary(color) do
    %{rotate | opaque_corners: color}
  end

  # The border is drawn on a canvas of `b_`, and the image is laid over `b_`
  # again at the end, so a translucent `b_` is there twice under the image and
  # its padding, and once under the border (measured on the live CDN,
  # 2026-12-13).
  defp colour_operation(%Operations.Border{} = border, color) when is_binary(color) do
    %{border | background: %Operations.Background{color: color}}
  end

  defp colour_operation(operation, _color) do
    operation
  end

  defp background_color(acc) do
    case find_one(acc.appended, Operations.Background) do
      %Operations.Background{color: color} -> color
      nil -> :transparent
    end
  end

  # What `x` and `y` mean depends on the crop mode.
  defp place_image(%{resize: %Operations.Resize{fit: :extract, gravity: gravity}} = acc)
       when gravity != :focalpoint do
    place_crop(relative_crop(acc))
  end

  defp place_image(acc) do
    if not is_nil(acc.resize) and Operations.Resize.pad?(acc.resize) do
      place_padding(acc)
    else
      with :ok <- check_coordinate("x", acc.focal_point.x),
           :ok <- check_coordinate("y", acc.focal_point.y) do
        apply_focal_point(acc)
      end
    end
  end

  # A decimal in any of `w`, `h`, `x` and `y` of `c_crop` makes all four
  # relative to the image, so `x_1` is its whole width and `h_300` three
  # hundred times its height (measured on the live CDN, 2026-12-13).
  defp relative_crop(%{resize: resize, focal_point: %{x: x, y: y}} = acc) do
    values = [resize.width, resize.height, x, y]

    if Enum.any?(values, &relative?/1) do
      %{
        acc
        | resize: %{
            resize
            | width: relative_side(resize.width),
              height: relative_side(resize.height)
          },
          focal_point: %{x: relative_offset(x), y: relative_offset(y)}
      }
    else
      acc
    end
  end

  defp relative?({:relative, _fraction}) do
    true
  end

  defp relative?({:relative, _fraction, _rounding}) do
    true
  end

  defp relative?(_value) do
    false
  end

  defp relative_side(side) when is_number(side) do
    {:relative, side * 1.0, :down}
  end

  defp relative_side(side) do
    side
  end

  defp relative_offset({:pixel, value}) do
    {:relative, value * 1.0}
  end

  defp relative_offset({:relative, value}) do
    {:relative, hundredths(value)}
  end

  defp relative_offset(nil) do
    nil
  end

  # `x` and `y` move the box of `c_crop` in from the edges its gravity names,
  # or right and down where it is centred, and from the top left with no
  # gravity. A negative one moves it from the top left whatever the gravity,
  # and the box is cut short where it runs past an edge. `g_auto` and `g_face`
  # ignore them (measured on the live CDN, 2026-12-13).
  defp place_crop(%{focal_point: %{x: nil, y: nil}} = acc) do
    {:ok, acc}
  end

  defp place_crop(%{resize: %Operations.Resize{gravity: gravity}} = acc)
       when gravity in [:auto, :face] do
    {:ok, acc}
  end

  defp place_crop(%{resize: resize, focal_point: %{x: x, y: y}} = acc) do
    x = crop_offset(x)
    y = crop_offset(y)

    cond do
      not acc.gravity_given? or resize.gravity == :north_west ->
        {:ok, %{acc | resize: %{resize | gravity: {:crop_offset, x, y}}}}

      negative?(x) or negative?(y) ->
        {:ok, %{acc | resize: %{resize | x_position: {:start, x}, y_position: {:start, y}}}}

      true ->
        {:ok, %{acc | resize: Operations.Resize.place(resize, center: :center_up, x: x, y: y)}}
    end
  end

  defp negative?({:relative, value}) do
    value < 0
  end

  defp negative?(value) do
    value < 0
  end

  # With padding, the gravity says which edges the image is against, and `x`
  # and `y` move it in from them, or right and down when it is centred, whatever
  # the density. They are relative to the image when the sides are. A spare
  # pixel of padding goes first (measured on the live CDN, 2026-12-12).
  defp place_padding(%{resize: resize, focal_point: %{x: x, y: y}} = acc) do
    relative? =
      match?({:relative, _, _}, resize.width) or match?({:relative, _, _}, resize.height)

    with {:ok, x} <- pad_offset("x", x, relative?),
         {:ok, y} <- pad_offset("y", y, relative?) do
      placed = Operations.Resize.place(resize, center: :center_up, x: x, y: y)
      {:ok, %{acc | resize: %{placed | gravity: resize.gravity}}}
    end
  end

  defp pad_offset(_key, nil, _relative?) do
    {:ok, 0}
  end

  defp pad_offset(_key, {_form, value}, true) do
    {:ok, {:relative, value}}
  end

  defp pad_offset(_key, {:pixel, value}, false) do
    {:ok, value}
  end

  defp pad_offset(key, {:relative, value}, false) do
    {:error, invalid(key, Float.to_string(value))}
  end

  defp check_coordinate(_key, nil) do
    :ok
  end

  defp check_coordinate(_key, {:pixel, value}) when value >= 0 do
    :ok
  end

  defp check_coordinate(_key, {:relative, value}) when value >= 0.0 and value <= 1.0 do
    :ok
  end

  defp check_coordinate(key, {_form, value}) do
    {:error, invalid(key, to_string(value))}
  end

  # `x` and `y` are a focal point in source pixels (integers, as the CDN
  # takes them) or, as an extension, relative to the image (decimals in
  # 0..1). Both must use the same form.
  defp apply_focal_point(
         %{resize: %Operations.Resize{gravity: :focalpoint} = resize, focal_point: %{x: x, y: y}} =
           acc
       )
       when not is_nil(x) and not is_nil(y) do
    with {:ok, gravity} <- focal_gravity(x, y) do
      {:ok, %{acc | resize: %{resize | gravity: gravity}}}
    end
  end

  # Without `x` or `y`, `g_xy_center` takes 0 for it, so the top left
  # (measured on the live CDN, 2026-12-13).
  defp apply_focal_point(%{resize: %Operations.Resize{gravity: :focalpoint} = resize} = acc) do
    with {:ok, gravity} <- focal_gravity_at(acc.focal_point) do
      {:ok, %{acc | resize: %{resize | gravity: gravity}}}
    end
  end

  defp apply_focal_point(acc) do
    {:ok, acc}
  end

  # `g_face:xy_center` falls back to the point `g_xy_center` would take.
  defp place_face_fallback(
         %{resize: %Operations.Resize{gravity: :face, face_fallback: :focalpoint} = resize} = acc
       ) do
    with {:ok, gravity} <- focal_gravity_at(acc.focal_point) do
      {:ok, %{acc | resize: %{resize | face_fallback: gravity}}}
    end
  end

  defp place_face_fallback(acc) do
    {:ok, acc}
  end

  defp focal_gravity_at(%{x: x, y: y}) do
    focal_gravity(x || zero_like(y), y || zero_like(x))
  end

  defp zero_like({:relative, _value}) do
    {:relative, 0.0}
  end

  defp zero_like(_pixel_or_nil) do
    {:pixel, 0}
  end

  defp crop_offset(nil) do
    0
  end

  defp crop_offset({:pixel, value}) do
    value
  end

  defp crop_offset({:relative, value}) do
    {:relative, value}
  end

  defp focal_gravity({:pixel, x}, {:pixel, y}) do
    {:ok, {:pixel, x, y}}
  end

  defp focal_gravity({:relative, x}, {:relative, y}) do
    {:ok, {:focal, x, y}}
  end

  defp focal_gravity({_x_form, x}, {_y_form, y}) do
    {:error,
     Error.new(:invalid_option, "x and y must both be pixels or both be relative",
       details: %{x: x, y: y}
     )}
  end

  defp stage_operations(acc) do
    [
      find_one(acc.appended, Operations.Orientation),
      find_one(acc.appended, Operations.Trim),
      find_one(acc.appended, Operations.Rotate),
      find_one(acc.appended, Operations.Flip),
      acc.resize,
      find_one(acc.appended, Operations.Background),
      find_one(acc.appended, Operations.Border),
      acc.adjust,
      find_one(acc.appended, Operations.Enhance),
      find_one(acc.appended, Operations.Colorspace),
      find_one(acc.appended, Operations.Sepia),
      find_one(acc.appended, Operations.Tint),
      find_one(acc.appended, Operations.ReplaceColor),
      find_one(acc.appended, Operations.Cartoonify),
      find_one(acc.appended, Operations.Pixelate),
      find_one(acc.appended, Operations.PixelateFaces),
      find_one(acc.appended, Operations.Sharpen),
      find_one(acc.appended, Operations.Blur),
      find_one(acc.appended, Operations.Vignette),
      find_one(acc.appended, Operations.Fade),
      find_one(acc.appended, Operations.Rounded),
      find_one(acc.appended, Operations.Opacity),
      acc.draw_layer
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp find_one(appended, module) do
    Enum.find(appended, fn operation -> operation.__struct__ == module end)
  end

  # Cloudinary's default crop mode is `c_scale`: both dimensions given
  # stretch to them; one keeps the aspect ratio. Cloudinary works out its
  # boxes in whole pixels (measured on the live CDN, 2026-12-13).
  defp ensure_resize(nil) do
    %Operations.Resize{fit: :squeeze, whole_pixels?: true}
  end

  defp ensure_resize(%Operations.Resize{} = resize) do
    resize
  end

  # Cloudinary takes whole degrees of either sign. A dot separates rotations
  # made one after another, so `a_22.5` turns by 22 and then 5 degrees.
  defp parse_degrees(key, value) when is_binary(value) do
    turns =
      value
      |> String.trim_trailing(".")
      |> String.split(".")
      |> Enum.map(&Number.parse_integer/1)

    if Enum.all?(turns, &match?({_degrees, ""}, &1)) do
      degrees = Enum.map(turns, &elem(&1, 0))
      {:ok, Enum.sum(degrees)}
    else
      {:error, invalid(key, value)}
    end
  end

  defp replace_or_append(appended, %module{} = operation) do
    case Enum.find_index(appended, fn existing -> existing.__struct__ == module end) do
      nil -> appended ++ [operation]
      index -> List.replace_at(appended, index, operation)
    end
  end

  defp invalid(key, value) do
    Error.new(:invalid_option, "invalid value for cloudinary option",
      details: %{key: key, value: value}
    )
  end

  defp cartoonify([]) do
    cartoonify([""])
  end

  defp cartoonify([line]) do
    line_strength = cartoon_line_strength(line)

    %Operations.Cartoonify{
      line_strength: line_strength,
      color_reduction: trunc(line_strength * 0.8)
    }
  end

  defp cartoonify([line, color | _ignored]) do
    %Operations.Cartoonify{
      line_strength: cartoon_line_strength(line),
      color_reduction: cartoon_color_reduction(color)
    }
  end

  defp cartoon_line_strength("") do
    50
  end

  defp cartoon_line_strength(value) do
    cartoon_number(value)
  end

  defp cartoon_color_reduction("bw") do
    :bw
  end

  defp cartoon_color_reduction(value) do
    cartoon_number(value)
  end

  # An optional sign and the leading digits, clamped to 0..100. Leading
  # zeros are dropped first, so a long run of digits is over 100 by its
  # length alone and never parsed.
  defp cartoon_number(value) do
    case Regex.run(~r/^([+-]?)0*(\d*)/, value) do
      [_, _sign, ""] -> 0
      [_, "-", _digits] -> 0
      [_, _sign, digits] when byte_size(digits) > 3 -> 100
      [_, _sign, digits] -> min(String.to_integer(digits), 100)
    end
  end

  defp drop_trailing_empty(parts) do
    parts
    |> Enum.reverse()
    |> Enum.drop_while(&(&1 == ""))
    |> Enum.reverse()
  end

  defp unsupported(key, message) do
    Error.new(:unsupported_option, message, details: %{key: key})
  end

  # With a point, a side is a fraction of the image's, to two decimals, and
  # `1.0` is the whole of it. Without one it is in pixels. A fraction under
  # 0.01 is 0, which `check_sides/1` allows in some modes.
  # A negative side, even `-0`, stays negative until the stage is finished:
  # see `one_pixel_sides/2`. `0` is refused.
  defp parse_side(key, "-" <> number = value) do
    case Number.parse(number) do
      {:ok, _number} -> {:ok, @negative_side}
      _other -> {:error, invalid(key, value)}
    end
  end

  defp parse_side(key, value) when is_binary(value) do
    if String.contains?(value, ".") do
      parse_relative_side(key, value)
    else
      parse_pos_integer(key, value)
    end
  end

  defp parse_relative_side(key, value) do
    case Number.parse(value) do
      {:ok, number} when number >= 0 ->
        {:ok, {:relative, hundredths(number), :down}}

      _ ->
        {:error, invalid(key, value)}
    end
  end

  defp hundredths(number) do
    trunc(Float.round(number * 100.0, 6)) / 100
  end

  # A number of pixels, whose fraction Cloudinary drops.
  defp parse_whole(key, value) do
    case Number.parse(value) do
      {:ok, number} -> {:ok, trunc(number)}
      :error -> {:error, invalid(key, value)}
    end
  end

  defp parse_pos_integer(key, value) when is_binary(value) do
    case Number.parse_integer(value) do
      {integer, ""} when integer > 0 -> {:ok, integer}
      _ -> {:error, invalid(key, value)}
    end
  end

  # The block size of a pixelation, which `scale_blocks/2` turns into a
  # scale. Zero and below leave the image as it is.
  defp block_scale(_key, "") do
    {:ok, {:auto, 1}}
  end

  defp block_scale(key, value) do
    case Number.parse_integer(value) do
      {block, ""} when block > 0 -> {:ok, block}
      {_none, ""} -> {:ok, :none}
      _other -> {:error, invalid(key, value)}
    end
  end

  # `e_sharpen:<n>` is a gaussian of sigma `n / 100` subtracted from the image,
  # scaled to add up to one, as ImageMagick's `-sharpen` does (measured on the
  # live CDN, 2026-12-12).
  defp sharpen_by_level(0) do
    %Operations.Sharpen{method: :unsharp_mask, amount: 0.0}
  end

  defp sharpen_by_level(n) do
    sigma = n / 100
    amount = 1 / (1 + 1 / (2 * :math.pi() * sigma * sigma))
    %Operations.Sharpen{method: :unsharp_mask, sigma: sigma, amount: amount}
  end

  defp parse_non_neg_integer(key, value) when is_binary(value) do
    case Number.parse_integer(value) do
      {integer, ""} when integer >= 0 -> {:ok, integer}
      _ -> {:error, invalid(key, value)}
    end
  end

  defp parse_int(key, value) when is_binary(value) do
    case Number.parse_integer(value) do
      {integer, ""} -> {:ok, integer}
      _ -> {:error, invalid(key, value)}
    end
  end

  # An integer is a coordinate in source pixels; a decimal is relative to the
  # image. Cloudinary refuses a plus sign.
  defp parse_coordinate(key, "+" <> _rest = value) do
    {:error, invalid(key, value)}
  end

  defp parse_coordinate(key, value) do
    case Number.parse_integer(value) do
      {integer, ""} -> {:ok, {:pixel, integer}}
      {_integer, "." <> _fraction} -> relative_coordinate(key, value)
      _ -> {:error, invalid(key, value)}
    end
  end

  defp relative_coordinate(key, value) do
    case Number.parse_float(value) do
      {float, ""} -> {:ok, {:relative, float}}
      _ -> {:error, invalid(key, value)}
    end
  end

  # ---------- per-key parsers ----------
  # Sizing -----------------------------------------------------------

  defp apply_entry(key, "+" <> _number = value, _acc, _strict?) when key in @plus_refused_keys do
    {:error, invalid(key, value)}
  end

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

  # A `dpr_` written with a decimal point is kept as a float: Cloudinary
  # rounds the box of `c_fit` and `c_limit` otherwise then (see
  # `round_box/2`).
  defp apply_entry("dpr", value, acc, _strict?) do
    case Number.parse(value) do
      {:ok, number} when number > 0 ->
        dpr = written_dpr(number, value)

        resize =
          Map.put(ensure_resize(acc.resize), :dpr, dpr)

        {:ok, %{acc | resize: resize, dpr: dpr, output: %{acc.output | dpr: dpr}}}

      _ ->
        {:error, invalid("dpr", value)}
    end
  end

  # `z_<float>` — face-zoom factor, only meaningful with
  # `g_face`. Range `[0.0, 1.0]` matches the IR's
  # `Resize.face_zoom` and the symmetric ImageKit `z-` /
  # Cloudflare `face-zoom=` parsers.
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

  defp apply_entry("c", value, acc, _strict?) do
    case Map.fetch(@c_to_fit, value) do
      {:ok, fit} ->
        {:ok, %{acc | resize: %{ensure_resize(acc.resize) | fit: fit}, crop: value}}

      :error ->
        {:error, invalid("c", value)}
    end
  end

  defp apply_entry("g", value, acc, _strict?) do
    with {:ok, fields} <- parse_gravity(value) do
      resize = Map.merge(ensure_resize(acc.resize), fields)
      {:ok, %{acc | resize: resize, gravity_given?: true}}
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

  # Output -----------------------------------------------------------

  # `pg_` picks a frame of an animation: `1` is the first, `0` the last and
  # `-1` the one before it. Cloudinary takes an integer with an optional
  # fraction, which it drops (`2.9` is frame 2), and refuses `+2`, `.5` and
  # `1e1` (measured on the live CDN, 2026-12-13).
  defp apply_entry("pg", value, acc, _strict?) do
    case Regex.run(~r/^(-?\d+)(?:\.\d*)?$/, value) do
      [_value, number] -> {:ok, %{acc | output: %{acc.output | frame: String.to_integer(number)}}}
      nil -> {:error, invalid("pg", value)}
    end
  end

  # `q_<n>` or `q_auto[:<level>]`, either with `:<chroma>`: `444` keeps the
  # colour of a JPEG whole and `420`, `422` and `440` halve it (measured on
  # the live CDN, 2026-12-13). Otherwise a JPEG samples its colour as a JPEG
  # source does. `q_0` keeps the quality of the source on the live CDN, which
  # libvips cannot read, so it leaves the default.
  defp apply_entry("q", value, acc, _strict?) do
    with {:ok, quality, chroma} <- parse_quality(value) do
      output =
        acc.output
        |> put_quality(quality)
        |> put_chroma(chroma)

      {:ok, %{acc | output: output}}
    end
  end

  defp apply_entry("f", value, acc, _strict?) do
    case Map.fetch(@f_to_atom, value) do
      {:ok, atom} -> {:ok, %{acc | output: %{acc.output | type: atom}}}
      :error -> {:error, invalid("f", value)}
    end
  end

  # Effects ----------------------------------------------------------

  # `b_auto` picks the colour from the image's content, which is not
  # implemented.
  defp apply_entry("b", "auto" <> _mode, _acc, _strict?) do
    {:error, unsupported("b", "Cloudinary b_auto is not supported")}
  end

  defp apply_entry("b", value, acc, _strict?) when is_binary(value) and value != "" do
    with {:ok, color} <- cloudinary_color("b", value) do
      {:ok,
       %{acc | appended: replace_or_append(acc.appended, %Operations.Background{color: color})}}
    end
  end

  defp apply_entry("e", value, acc, _strict?) when is_binary(value) do
    case String.split(value, ":", parts: 2) do
      [name] -> apply_effect(name, "", acc)
      [name, sub_value] -> apply_effect_parameters(name, sub_value, acc)
    end
  end

  # Geometry ---------------------------------------------------------

  # `a_ignore` keeps the pixels as stored instead of turning the image
  # upright from its EXIF orientation, which Cloudinary does by default.
  defp apply_entry("a", "ignore", acc, _strict?) do
    operation = %Operations.Orientation{value: 1}
    {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}
  end

  # Cloudinary rotates clockwise by any angle; the exposed corners are
  # transparent (white in a JPEG).
  defp apply_entry("a", value, acc, _strict?) do
    with {:ok, degrees} <- parse_degrees("a", value) do
      operation = %Operations.Rotate{angle: Operations.Rotate.normalise_angle(degrees)}
      {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}
    end
  end

  defp apply_entry("bo", value, acc, _strict?) do
    # bo_<W>px_solid_<rgb:RRGGBB> or bo_<W>px_solid_<color>
    case String.split(value, "_", parts: 3) do
      [width_str, "solid", color] ->
        width_str = String.trim_trailing(width_str, "px")

        with {:ok, width} <- parse_whole("bo", width_str),
             {:ok, color} <- cloudinary_color("bo", color) do
          operation = %Operations.Border{
            color: color,
            top: width,
            right: width,
            bottom: width,
            left: width,
            order: :last
          }

          {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}
        end

      _ ->
        {:error, invalid("bo", value)}
    end
  end

  defp apply_entry("fl", "force_strip", acc, _strict?) do
    # Strip metadata is implicit in our encoder (we don't carry it).
    # Recognised so users with `fl_force_strip` in their URLs don't
    # get rejected.
    {:ok, acc}
  end

  # Converts to sRGB, as on the live CDN (measured 2026-12-12).
  defp apply_entry("fl", "strip_profile", acc, _strict?) do
    {:ok, %{acc | output: %{acc.output | color_profile: :srgb}}}
  end

  defp apply_entry("fl", "preserve_transparency", acc, _strict?) do
    {:ok, acc}
  end

  # Bare, `:semi` and `:steep` are progressive at any size and `:none`
  # baseline (measured 2026-12-13); the scan scripts of `:semi` and
  # `:steep` are not reproduced.
  defp apply_entry("fl", "progressive:none", acc, _strict?) do
    {:ok, %{acc | output: %{acc.output | progressive: false}}}
  end

  defp apply_entry("fl", progressive, acc, _strict?)
       when progressive in ["progressive", "progressive:semi", "progressive:steep"] do
    {:ok, %{acc | output: %{acc.output | progressive: true}}}
  end

  defp apply_entry("fl", "lossy", acc, _strict?) do
    {:ok, %{acc | output: %{acc.output | lossy: true}}}
  end

  defp apply_entry("fl", value, _acc, _strict?) do
    {:error, invalid("fl", value)}
  end

  # Rounded corners ----------------------------------------------------
  #
  # Cloudinary `r_<n>` — n is the corner radius in pixels.
  # `r_max` produces a fully circular / pill-shaped result.
  defp apply_entry("r", "max", acc, _strict?) do
    operation = %Operations.Rounded{radius: :max}
    {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}
  end

  defp apply_entry("r", value, acc, _strict?) do
    case parse_whole("r", value) do
      {:ok, 0} ->
        {:ok, %{acc | appended: Enum.reject(acc.appended, &is_struct(&1, Operations.Rounded))}}

      {:ok, radius} ->
        operation = %Operations.Rounded{radius: radius}
        {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}

      {:error, _} = error ->
        error
    end
  end

  # Mid-pipeline opacity -----------------------------------------------
  #
  # Cloudinary `o_<n>` — n is a 0..100 opacity percentage.
  defp apply_entry("o", value, acc, _strict?) do
    case Number.parse(value) do
      {:ok, 100} ->
        {:ok, acc}

      {:ok, percent} when percent < 100 ->
        operation = %Operations.Opacity{factor: percent / 100}
        {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}

      _ ->
        {:error, invalid("o", value)}
    end
  end

  # Colorspace -------------------------------------------------------

  defp apply_entry("cs", value, acc, _strict?) do
    case Map.fetch(@cs_to_target, value) do
      {:ok, target} ->
        operation = %Operations.Colorspace{target: target}
        {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}

      :error ->
        {:error,
         Error.new(
           :unsupported_option,
           "cloudinary `cs_#{value}` not implemented. " <>
             "Custom-ICC profiles (Adobe RGB, ProPhoto, etc.) need an `Operations.IccTransform{}` " <>
             "operation constructed programmatically with `profile: \"path/to/profile.icc\"` — " <>
             "the parser does not synthesise these from URL strings.",
           details: %{key: "cs", value: value}
         )}
    end
  end

  # Overlays ---------------------------------------------------------

  defp apply_entry("l", value, acc, _strict?) when is_binary(value) and value != "" do
    # Single-public-id overlay, treated as a relative path
    # against the source resolver.
    case Image.Plug.Source.path("/" <> value) do
      {:ok, source} ->
        layer = %Operations.Draw.Layer{source: source}
        {:ok, %{acc | draw_layer: %Operations.Draw{layers: [layer]}}}

      {:error, _} = error ->
        error
    end
  end

  # Unsupported keys -------------------------------------------------

  defp apply_entry(key, _value, _acc, _strict?) when is_map_key(@unsupported_keys, key) do
    {:error, unsupported(key, Map.fetch!(@unsupported_keys, key))}
  end

  # Unknown keys -----------------------------------------------------

  defp apply_entry(key, _value, acc, false) do
    Logger.debug(fn -> "image_plug: ignoring unknown cloudinary option #{inspect(key)}" end)
    {:ok, acc}
  end

  defp apply_entry(key, value, _acc, true) do
    {:error,
     Error.new(:unknown_option, "unknown cloudinary option key",
       details: %{key: key, value: value}
     )}
  end

  defp apply_effect_parameters(name, parameters, acc) do
    if name not in @plus_signed_effects and plus_signed?(parameters) do
      {:error, invalid("e_" <> name, parameters)}
    else
      apply_effect(name, parameters, acc)
    end
  end

  defp plus_signed?(parameters) do
    parameters
    |> String.split(":")
    |> Enum.any?(&String.starts_with?(&1, "+"))
  end

  defp written_dpr(dpr, value) do
    if String.contains?(value, ".") do
      dpr * 1.0
    else
      dpr
    end
  end

  defp parse_gravity(value) do
    case String.split(value, ":") do
      [face | fallbacks] when face in ["face", "faces"] ->
        face_gravity(fallbacks, [], value)

      ["auto" | qualifiers] ->
        auto_gravity(qualifiers, value)

      [_name] ->
        fixed_gravity(value)

      _other ->
        {:error, invalid("g", value)}
    end
  end

  defp fixed_gravity(value) do
    case Map.fetch(@g_to_gravity, value) do
      {:ok, gravity} -> {:ok, %{gravity: gravity}}
      :error -> {:error, invalid("g", value)}
    end
  end

  defp face_gravity(["auto" | qualifiers], _fallbacks, value) do
    with {:ok, _fields} <- auto_gravity(qualifiers, value) do
      {:ok, %{gravity: :face, face_fallback: :auto}}
    end
  end

  defp face_gravity([fallback | rest], fallbacks, value) when fallback in @face_fallbacks do
    face_gravity(rest, [fallback | fallbacks], value)
  end

  defp face_gravity([], fallbacks, _value) do
    {:ok, %{gravity: :face, face_fallback: face_fallback(fallbacks)}}
  end

  defp face_gravity(_fallbacks, _given, value) do
    {:error, invalid("g", value)}
  end

  defp face_fallback(fallbacks) do
    cond do
      "north" in fallbacks -> :north
      "xy_center" in fallbacks -> :focalpoint
      "center" in fallbacks -> :center
      true -> :north
    end
  end

  defp auto_gravity(qualifiers, value) do
    areas = Enum.count(qualifiers, &String.starts_with?(&1, "aoi_"))

    if areas <= 1 and Enum.all?(qualifiers, &auto_qualifier?/1) do
      {:ok, %{gravity: :auto}}
    else
      {:error, invalid("g", value)}
    end
  end

  defp auto_qualifier?("aoi_" <> _box = qualifier) do
    Regex.match?(@auto_area, qualifier)
  end

  defp auto_qualifier?(qualifier) do
    qualifier in ["", "thirds_0"] or digits?(qualifier) or
      (Regex.match?(@auto_name, qualifier) and qualifier not in @auto_refused)
  end

  defp digits?(qualifier) do
    Regex.match?(@auto_digits, qualifier)
  end

  # ---------- effect dispatch ----------

  # `e_trim[:<tolerance>][:<colour>]`. Cloudinary trims an edge whose
  # colour is within `tolerance` percent (0..100, default 10) of the
  # corner pixels, or of the colour given, on each channel; measured on
  # the live CDN, a tolerance `t` trims a per-channel difference of up to
  # `t × 2.55`.
  defp apply_effect("trim", value, acc) do
    with {:ok, operation} <- parse_trim(value) do
      {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}
    end
  end

  defp apply_effect("blur", "", acc) do
    apply_effect("blur", "100", acc)
  end

  # A true gaussian of sigma `n / 100`, up to 2000, and no blur at all for
  # 0 and 1 (measured on the live CDN, 2026-12-12).
  defp apply_effect("blur", value, acc) do
    with {:ok, n} <- parse_non_neg_integer("e_blur", value) do
      operation = %Operations.Blur{sigma: cloudinary_blur_sigma(n), mask: :full}
      {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}
    end
  end

  # Without a level the live CDN sharpens with a different mask, not with the
  # documented default of 100 (measured 2026-12-12).
  defp apply_effect("sharpen", "", acc) do
    operation = %Operations.Sharpen{
      method: :unsharp_mask,
      sigma: 1.5,
      amount: 1.0,
      threshold: 0.025
    }

    {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}
  end

  defp apply_effect("sharpen", value, acc) do
    with {:ok, n} <- parse_non_neg_integer("e_sharpen", value) do
      operation = sharpen_by_level(min(n, 2000))
      {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}
    end
  end

  # The level of each without a number, and its ends, are those of the live
  # CDN (measured 2026-12-12).
  defp apply_effect(effect, "", acc) when effect in ~w(brightness saturation) do
    apply_effect(effect, "80", acc)
  end

  defp apply_effect(effect, "", acc) when effect in ~w(contrast gamma) do
    apply_effect(effect, "0", acc)
  end

  defp apply_effect("brightness", value, acc) do
    with {:ok, level} <- parse_int("e_brightness", value) do
      if level > -100 do
        adjust_effect(:brightness, level, acc)
      else
        {:error, invalid("e_brightness", value)}
      end
    end
  end

  defp apply_effect("contrast", value, acc) do
    with {:ok, level} <- parse_int("e_contrast", value) do
      adjust_effect(:contrast, between(level, -100, 100), acc)
    end
  end

  defp apply_effect("saturation", value, acc) do
    with {:ok, level} <- parse_int("e_saturation", value) do
      adjust_effect(:saturation, level, acc)
    end
  end

  defp apply_effect("gamma", value, acc) do
    with {:ok, level} <- parse_int("e_gamma", value) do
      adjust_effect(:gamma, between(level, -50, 150), acc)
    end
  end

  defp apply_effect(grayscale, _, acc) when grayscale in ~w(grayscale greyscale) do
    {:ok, %{acc | adjust: %Operations.Adjust{method: :luma, saturation: 0.0}}}
  end

  # Cloudinary `e_replace_color:<to>[:<tolerance>[:<from>]]`. `<from>` is a
  # prominent colour of the image by default, and whatever follows it is
  # ignored. Colour values may take the `rgb:RRGGBB` form which contains its
  # own colon — `glue_rgb/1` rejoins those before the per-position split.
  defp apply_effect("replace_color", value, acc) do
    [to | rest] = glue_rgb(String.split(value, ":"))
    tolerance = Enum.at(rest, 0, "")
    from = Enum.at(rest, 1, "")

    with {:ok, threshold} <- replace_threshold(tolerance, from),
         {:ok, to} <- cloudinary_color("e_replace_color", to),
         {:ok, from} <- replaced_color(from) do
      operation = %Operations.ReplaceColor{
        method: :shift,
        to: to,
        from: from,
        threshold: threshold
      }

      {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}
    end
  end

  # `e_improve` and the `e_auto_*` family map to `Image.enhance/2`,
  # a sensible-defaults stack of luminance equalisation +
  # saturation boost + mild sharpen. Cloudinary's hosted versions
  # are ML-driven; we approximate.
  defp apply_effect(name, _value, acc)
       when name in ~w(improve auto_brightness auto_color auto_contrast) do
    operation = %Operations.Enhance{}
    {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}
  end

  # `e_vignette[:N]` — N is 0..100, default 20. Cloudinary reads a number
  # outside the range as the nearest end of it.
  defp apply_effect("vignette", "", acc) do
    apply_effect("vignette", "20", acc)
  end

  defp apply_effect("vignette", value, acc) do
    case Number.parse_integer(value) do
      {n, ""} ->
        operation = %Operations.Vignette{
          strength: min(max(n, 0), 100) / 100
        }

        {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}

      _other ->
        {:error, invalid("e_vignette", value)}
    end
  end

  # `e_sepia[:N]` — N is a percentage, 80 without a value. Cloudinary
  # documents 1 to 100 and takes any integer. 0 is mostly yellow, not the
  # image as it is (measured on the live CDN, 2026-12-13).
  defp apply_effect("sepia", "", acc) do
    apply_effect("sepia", "80", acc)
  end

  defp apply_effect("sepia", value, acc) do
    case Number.parse_integer(value) do
      {n, ""} ->
        operation = %Operations.Sepia{method: :threshold, strength: n / 100}
        {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}

      _other ->
        {:error, invalid("e_sepia", value)}
    end
  end

  # `e_pixelate[:N]` — N is the block size in pixels. Without a value
  # the blocks are sized from the image. `finish_operation/4` applies the
  # density and the largest block.
  defp apply_effect("pixelate", value, acc) do
    with {:ok, scale} <- block_scale("e_pixelate", value) do
      operation = %Operations.Pixelate{scale: scale}
      {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}
    end
  end

  # `e_pixelate_faces[:N]` — the same block sizes as
  # `e_pixelate`, but only the regions occupied by detected
  # faces are pixelated. Requires the optional `:image_vision`
  # dependency at runtime; without it the interpreter
  # silently no-operations (returns the source image unchanged).
  defp apply_effect("pixelate_faces", value, acc) do
    with {:ok, scale} <- block_scale("e_pixelate_faces", value) do
      operation = %Operations.PixelateFaces{scale: scale}
      {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}
    end
  end

  # `e_cartoonify[:<line_strength>][:<color_reduction>|bw]`, read as the
  # live CDN reads it (measured 2026-12-13): the parts are split on `:` with
  # empty ones at the end dropped, and any after the second ignored. Each
  # number is read as C's `atoi` reads it, an optional sign and the leading
  # digits (`2.5` is 2, `7x` is 7, `abc` and an empty part are 0), and
  # clamped to 0..100. An empty or missing line strength is 50, and a missing
  # colour reduction is 0.8 times the line strength, so `e_cartoonify` is
  # 50:40. Only `bw` in lower case is grey. Cloudinary never refuses one.
  defp apply_effect("cartoonify", value, acc) do
    operation = cartoonify(drop_trailing_empty(String.split(value, ":")))
    {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}
  end

  # `e_fade[:N]` fades a video in, or out for a negative N. On a still image
  # the live CDN takes any whole number, of either sign, and changes nothing,
  # and refuses anything else (measured 2026-12-13).
  defp apply_effect("fade", value, acc) do
    if value == "" or Regex.match?(@whole_number, value) do
      {:ok, acc}
    else
      {:error, invalid("e_fade", value)}
    end
  end

  defp apply_effect(name, _value, _acc) when is_map_key(@unsupported_effects, name) do
    {:error, unsupported("e_#{name}", Map.fetch!(@unsupported_effects, name))}
  end

  defp apply_effect(name, value, _acc) do
    {:error,
     Error.new(:unknown_option, "unknown cloudinary effect",
       details: %{key: "e_#{name}", value: value}
     )}
  end

  defp cloudinary_blur_sigma(n) when n <= 1 do
    0.0
  end

  defp cloudinary_blur_sigma(n) do
    min(n, 2000) / 100
  end

  defp adjust_effect(field, level, acc) do
    {:ok, %{acc | adjust: Map.put(%Operations.Adjust{method: :hsl}, field, 1 + level / 100)}}
  end

  defp between(level, least, most) do
    level
    |> max(least)
    |> min(most)
  end

  # `b_<color>` accepts `rgb:RRGGBB`, `rgb:RRGGBBAA`, `<colorname>`,
  # or `auto:border` etc. We map the common rgb form; everything else
  # is forwarded verbatim to libvips' colour parser via
  # `Image.flatten/2`.
  defp parse_trim("") do
    {:ok, %Operations.Trim{mode: :border, threshold: trim_threshold(10)}}
  end

  defp parse_trim(value) do
    case String.split(value, ":", parts: 2) do
      [tolerance] -> trim_operation(tolerance, nil, value)
      [tolerance, color] -> trim_operation(tolerance, color, value)
    end
  end

  defp trim_operation(tolerance, color, value) do
    with {:ok, percent} <- trim_tolerance(tolerance, value),
         {:ok, rgb} <- trim_color(color, value) do
      {:ok, %Operations.Trim{mode: :border, threshold: trim_threshold(percent), color: rgb}}
    end
  end

  defp trim_tolerance(tolerance, value) do
    case Number.parse_integer(tolerance) do
      {percent, ""} when percent in 0..100 -> {:ok, percent}
      _other -> {:error, invalid("e_trim", value)}
    end
  end

  # Cloudinary reads a negative tolerance as 0, which changes nothing.
  defp replace_threshold("", "") do
    replace_threshold("50", "")
  end

  defp replace_threshold(tolerance, _from) do
    case Number.parse_float(tolerance) do
      {number, ""} -> {:ok, max(number, 0.0)}
      _other -> {:error, invalid("e_replace_color", tolerance)}
    end
  end

  # A colour name or a hex code, with or without `#`.
  defp trim_color(nil, _value) do
    {:ok, nil}
  end

  # The colour is read up to a further colon. An empty one, `rgb` and `hsl`
  # are black, and so is a colour name after a sign, where anything else
  # after a sign is refused (measured on the live CDN, 2026-12-13).
  defp trim_color(color, value) do
    [name | _rest] = String.split(color, ":", parts: 2)
    trim_color_name(name, value)
  end

  defp trim_color_name(name, _value) when name in @black_trim_colors do
    {:ok, [0, 0, 0]}
  end

  defp trim_color_name(<<sign, name::binary>>, value) when sign in [?+, ?-] do
    if Regex.match?(@color_name, name) and match?({:ok, _color}, Color.new(name)) do
      {:ok, [0, 0, 0]}
    else
      {:error, invalid("e_trim", value)}
    end
  end

  defp trim_color_name(color, value) do
    case Color.new(color) do
      {:ok, %Color.SRGB{r: r, g: g, b: b}} ->
        {:ok, [round(r * 255), round(g * 255), round(b * 255)]}

      _other ->
        {:error, invalid("e_trim", value)}
    end
  end

  defp trim_threshold(percent) do
    div(percent * 255, 100)
  end

  defp replaced_color("") do
    {:ok, :auto}
  end

  defp replaced_color(value) do
    cloudinary_color("e_replace_color", value)
  end
end
