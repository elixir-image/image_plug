defmodule Image.Plug.Provider.Imgix.Options do
  @moduledoc """
  Parses an [imgix](https://docs.imgix.com/en/latest/apis/rendering)
  query string into a canonical `Image.Plug.Pipeline`.

  Imgix exposes ~80 documented parameters. This parser implements the
  common subset that maps cleanly onto the canonical IR:

  * Sizing: `w`, `h`, `dpr`, `fit`, `crop`, `fp-x`, `fp-y`.

  * Output: `q`, `fm`, `auto` (multi-value `format,compress`).

  * Effects: `bg`, `blur`, `sharp`, `bri`, `con`, `sat`, `gam`.

  * Geometry: `flip`, `rot`, `trim`, `trimcolor`, `border`.

  * Overlays: `mark` and its `mark-*` styles, up to four layers
    (`mark[1]` to `mark[3]`); see `Image.Plug.Provider.Imgix.Watermark`.

  * Signing: `s`, `expires` — handled by
    `Image.Plug.Provider.Imgix.Signing`, not here.

  Each of these can also be given under the other names imgix has
  for it, such as `width` for `w` and `mono` for `monochrome`.

  A parameter that imgix defines and this parser does not implement,
  such as `txt` or `blend`, returns an `:unsupported_option` error by
  default; pass `strict?: false` to log and ignore it. A value this
  parser cannot read, such as `monochrome=xyz` or an unknown `crop`, is
  an `:invalid_option` error by default; with `strict?: false` it is
  logged and the parameter ignored, as imgix does. A parameter
  that is not imgix's, such as the `vsn` that Phoenix adds to a static
  path or a `utm_source`, is always ignored, as imgix does.

  Custom-ICC colourspaces (`cs=adobergb1998`, `cs=appleRGB`, etc.)
  return `:unsupported_option` — the parser does not synthesise
  those from URL strings. Construct an `Operations.IccTransform{profile,
  intent}` operation directly, or wire an application-level alias map.
  See `guides/imgix_conformance.md` for the per-option matrix.

  """

  alias Image.Plug.{Error, Pipeline}
  alias Image.Plug.Pipeline.Operations
  alias Image.Plug.Provider.Imgix.Watermark
  alias Image.Plug.Provider.Number

  require Logger

  @signing_keys ~w(s expires)
  @ignored_keys ~w(ixlib ixid)

  # The blocks of `px`, in pixels. imgix reads a larger size as the
  # largest (measured on the live CDN, 2026-12-12).
  @largest_block 100
  @smallest_block 0.01

  # The other names imgix has for the parameters implemented here, from
  # https://github.com/imgix/imgix-url-params. The short names without a
  # hyphen that `Watermark` reads itself are not repeated.
  @aliases %{
    "f" => "fit",
    "fillcolor" => "fill-color",
    "height" => "h",
    "m" => "mark",
    "ma" => "mark-align",
    "malph" => "mark-alpha",
    "mb" => "mark-base",
    "mf" => "mark-fit",
    "mh" => "mark-h",
    "mono" => "monochrome",
    "mp" => "mark-pad",
    "ms" => "mark-scale",
    "mtile" => "mark-tile",
    "mw" => "mark-w",
    "mx" => "mark-x",
    "my" => "mark-y",
    "trim-color" => "trimcolor",
    "width" => "w"
  }

  # The parameters imgix defines and this parser does not implement, from the
  # same list: whole families by their prefix, then the names without one.
  @family ~r/\A(?:background|bg|blend|border|corner|duotone|face|fill|fp|grid|jpe?g|license-plate|lp|mark|mask|max|min|object-removal|pad|pdf|rasterize|rot|svg|trim|txt|upscale|video)-/

  @unimplemented ~w(annotation ar chromasub colorquant colors dl dpi duotone exp faceindex
                    facepad faces fps high htn hue interval inv invert iptc loop lossless
                    mark mask maskbg nr nrs pad page palette prefix rect reverse rott rottype shad
                    skip transparency trimmd trimpad trimsd trimtol upscale usm usmrad vib
                    b ba balph bc bf bh blend blendalign blendalpha blendclr blendcolor blendcrop
                    blendfit blendh blendmode blendpad blendsize blendw blendx blendy bm bp bs bw
                    bx by t ta tc tcl tf tl tp tsh tsz tt txt txtalign txtclip txtclr txtcolor
                    txtfit txtfont txtlead txtline txtlineclr txtlinecolor txtpad txtshad txtsize
                    txttrack txtwidth txtx txty)

  # The gravities that centre a crop across the image.
  @centred_across [:center, :north, :south]

  @fit_atoms %{
    "clip" => :contain,
    "clamp" => :pad_extend,
    "crop" => :cover,
    "fill" => :pad,
    "fillmax" => :pad_scale_down,
    "max" => :scale_down,
    "min" => :aspect_crop,
    "scale" => :squeeze
  }

  # `crop` is a list of these, in any order and any case. `entropy` and
  # `edges` win over the rest, then `focalpoint`, then the edges, of which
  # `top` wins over `bottom` and `left` over `right`. `faces` falls back to
  # what the rest gives when no face is found (measured on the live CDN,
  # 2026-12-13).
  @crop_values ["top", "bottom", "left", "right", "faces", "entropy", "edges", "focalpoint", ""]

  @edges_to_gravity %{
    {nil, nil} => :center,
    {"top", nil} => :north,
    {"bottom", nil} => :south,
    {nil, "left"} => :west,
    {nil, "right"} => :east,
    {"top", "left"} => :north_west,
    {"top", "right"} => :north_east,
    {"bottom", "left"} => :south_west,
    {"bottom", "right"} => :south_east
  }

  # Where each compass gravity places the crop, as fractions of the slack.
  @gravity_fractions %{
    center: {0.5, 0.5},
    north: {0.5, 0.0},
    south: {0.5, 1.0},
    west: {0.0, 0.5},
    east: {1.0, 0.5},
    north_west: {0.0, 0.0},
    north_east: {1.0, 0.0},
    south_west: {0.0, 1.0},
    south_east: {1.0, 1.0}
  }

  @compass_gravities Map.keys(@gravity_fractions)

  @fm_atoms %{
    "jpg" => :jpeg,
    "jpeg" => :jpeg,
    "png" => :png,
    "png8" => :png,
    "png32" => :png,
    "webp" => :webp,
    "avif" => :avif,
    "jxl" => :jxl,
    "gif" => :gif
  }

  # The formats imgix encodes that we do not. Any other `fm` imgix ignores.
  @unsupported_fm ["jp2", "jxr", "json", "blurhash", "mp4", "webm"]

  @flip_atoms %{
    "h" => :horizontal,
    "v" => :vertical,
    "hv" => :both
  }

  # imgix's `cs=<value>`, as the live CDN reads it (measured 2026-12-13):
  # `srgb`, `tinysrgb`, `strip` and `cmyk` all give sRGB, `cmyk` included,
  # `adobergb1998` gives Adobe RGB (1998) and `rgb` Apple's Generic RGB, each
  # with its profile. Any other value is ignored.
  @cs_to_target %{
    "srgb" => :srgb,
    "tinysrgb" => :srgb,
    "strip" => :srgb,
    "cmyk" => :srgb,
    "adobergb1998" => :adobe_rgb,
    "rgb" => :apple_rgb
  }

  @unsupported_auto %{
    "redeye" => "imgix `auto=redeye` is not implemented",
    "true" =>
      "imgix `auto=true` is unspecified; pass an explicit value like `auto=format,compress`"
  }

  # Most imgix numbers, read as C's `strtod` reads them: a decimal with an
  # exponent, or hexadecimal with a fraction, either with a sign.
  @decimal_number ~r/\A[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]{1,3})?\z/
  @hex_number ~r/\A([+-]?)0[xX]([0-9a-fA-F]{1,8})(?:\.([0-9a-fA-F]{0,8}))?\z/
  @largest_number 999_999_999

  # `border` is a width and a colour. With a comma between them the width is
  # whole pixels, or with a decimal point a fraction of a pixel, and up to 1
  # a fraction of the image's shorter side. Without a comma it is the whole
  # number before any one character, and the rest is the colour (measured on
  # the live CDN, 2026-12-13).
  @border_width ~r/\A(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)\z/
  @border_without_comma ~r/\A([0-9]+).(.*)\z/su

  # A colour of letters and digits that is not one draws black; anything else
  # draws no border.
  @border_color ~r/\A[0-9A-Za-z]+\z/

  # The longest side of the box a resize fits in: a longer one is scaled down
  # to it, both sides by one factor (measured on the live CDN, 2026-12-13).
  @max_side 16_384

  # The largest `dpr`, and the largest density a `DPR` hint gives with
  # `ch=dpr` (measured on the live CDN, 2026-12-13).
  @max_dpr 5
  @max_hinted_dpr 8

  # `auto=compress`, and `Save-Data: on` with `ch=save-data`, write this
  # quality unless `q` is given (measured on the live CDN, 2026-12-13).
  @compressed_quality 45

  # A `Width` hint is a whole number of pixels, without a sign.
  @whole_number ~r/\A[0-9]+\z/

  @doc """
  Parses an imgix query string into an `Image.Plug.Pipeline`.

  ### Arguments

  * `query_string` — the raw query string (no leading `?`).

  * `parser_options` is a keyword list of options.

  ### Options

  * `:strict?` — when `true`, the default, a parameter imgix defines
    and this parser does not implement returns an `:unsupported_option`
    error, and a value it cannot read an `:invalid_option` error; when
    `false` both are logged and the parameter ignored, as imgix ignores
    a value it cannot read. Parameters that are not imgix's are ignored
    either way.

  * `:client_dpr` is the value of the request's `DPR` header, or `nil`,
    the default, when it has none. With `ch=dpr` a positive one is the
    density in place of `dpr`, up to 8, and the pipeline varies on
    `DPR`.

  * `:client_width` is the value of the request's `Width` header, or
    `nil`, the default. With `ch=width` a whole number is the width in
    place of `w`, not scaled by `dpr`, unless only `h` is given, and the
    pipeline varies on `Width`.

  * `:save_data` is the value of the request's `Save-Data` header, or
    `nil`, the default. With `ch=save-data`, `on` is `auto=compress`, and
    the pipeline varies on `Save-Data`.

  ### Returns

  * `{:ok, pipeline}` on success.

  * `{:error, %Image.Plug.Error{}}` on the first malformed entry.

  ### Example

      iex> alias Image.Plug.Provider.Imgix.Options
      iex> {:ok, pipeline} = Options.parse("w=200&fit=crop&fm=webp&q=80")
      iex> [resize] = pipeline.operations
      iex> {resize.width, resize.fit}
      {200, :cover}
      iex> pipeline.output.type
      :webp

  """
  @spec parse(String.t(), keyword()) :: {:ok, Pipeline.t()} | {:error, Error.t()}
  def parse(query_string, parser_options \\ []) when is_binary(query_string) do
    strict? = Keyword.get(parser_options, :strict?, true)
    hints = Map.new([:client_dpr, :client_width, :save_data], &{&1, parser_options[&1]})

    params =
      query_string
      |> URI.decode_query()
      |> Map.drop(@signing_keys ++ @ignored_keys)
      |> rename_aliases()

    with {:ok, layers, others} <- Watermark.layers(params) do
      reduce_entries(others, draw_operation(layers), strict?, hints)
    end
  end

  # A parameter given under both names has the value of the usual one.
  defp rename_aliases(params) do
    Enum.reduce(params, params, fn {key, value}, renamed ->
      {name, index} = split_index(key)

      case Map.fetch(@aliases, name) do
        {:ok, usual} ->
          renamed
          |> Map.delete(key)
          |> Map.put_new(usual <> index, value)

        :error ->
          renamed
      end
    end)
  end

  # `mark[1]` is the parameter `mark` of layer 1.
  defp split_index(key) do
    case String.split(key, "[", parts: 2) do
      [name] -> {name, ""}
      [name, index] -> {name, "[" <> index}
    end
  end

  defp draw_operation([]) do
    nil
  end

  defp draw_operation([_ | _] = layers) do
    %Operations.Draw{layers: layers}
  end

  defp reduce_entries(params, draw_operation, strict?, hints) do
    initial =
      {:ok,
       %{
         resize: nil,
         adjust: nil,
         # A JPEG of more than 128 × 128 pixels is progressive on the live
         # CDN, whatever `fm` names (measured 2026-12-13).
         output: %Operations.Format{
           type: :source,
           color_profile: :keep,
           progressive: {:above_pixels, 16_384}
         },
         draw_layer: draw_operation,
         appended: [],
         focal_point: %{x: nil, y: nil},
         trim_by_color?: false,
         hints: hints,
         hinted_dpr?: false,
         width_hint: nil,
         compressed?: false,
         quality_given?: false,
         vary: [],
         fill: nil,
         fill_color: nil
       }}

    params
    |> Enum.sort()
    |> Enum.reduce_while(initial, fn {key, value}, {:ok, acc} ->
      key
      |> apply_entry(value, acc, strict?)
      |> next_entry(acc, strict?)
    end)
    |> finalise()
  end

  defp next_entry({:ok, acc}, _acc, _strict?) do
    {:cont, {:ok, acc}}
  end

  # imgix serves a parameter with a value it cannot read as if it were not
  # there (measured on the live CDN for every parameter here, 2026-12-13).
  defp next_entry({:error, %Error{tag: :invalid_option} = error}, acc, false) do
    Logger.debug(fn -> "image_plug: ignoring imgix #{inspect(error.details)}" end)
    {:cont, {:ok, acc}}
  end

  defp next_entry({:error, _} = error, _acc, _strict?) do
    {:halt, error}
  end

  defp finalise({:error, _} = error) do
    error
  end

  defp finalise({:ok, acc}) do
    acc =
      acc
      |> compressed_quality()
      |> apply_width_hint()

    pipeline =
      Pipeline.new(provider: Image.Plug.Provider.Imgix, vary: acc.vary)
      |> Pipeline.put_output(acc.output)
      |> append_in_canonical_order(
        place_crop(apply_focal_point(order_rotation(pad_background(acc))))
      )

    {:ok, pipeline}
  end

  # imgix centres a `crop=focalpoint` crop on `fp-x`/`fp-y`, clamped to
  # the image, which is `{:focal, x, y}`, with 0.5 for one not given.
  defp apply_focal_point(
         %{resize: %Operations.Resize{gravity: :focalpoint} = resize, focal_point: fp} = acc
       ) do
    %{acc | resize: %{resize | gravity: focal_gravity(fp)}}
  end

  # `crop=faces,focalpoint` falls back to the focal point.
  defp apply_focal_point(
         %{resize: %Operations.Resize{gravity: :face, face_fallback: :focalpoint} = resize} = acc
       ) do
    %{acc | resize: %{resize | face_fallback: focal_gravity(acc.focal_point)}}
  end

  # Without `crop=focalpoint`, `fp-x` and `fp-y` place the crop by the
  # fraction of the slack on their own axes, over any edge `crop=` names,
  # and the edge or the centre places the other axis. `crop=faces` falls
  # back to that place when it finds no face (measured on the live CDN,
  # 2026-12-13).
  defp apply_focal_point(
         %{resize: %Operations.Resize{gravity: :face, face_fallback: fallback} = resize} = acc
       )
       when is_atom(fallback) do
    %{acc | resize: %{resize | face_fallback: slack_gravity(fallback, acc.focal_point)}}
  end

  defp apply_focal_point(%{resize: %Operations.Resize{gravity: gravity} = resize} = acc)
       when gravity in @compass_gravities do
    %{acc | resize: %{resize | gravity: slack_gravity(gravity, acc.focal_point)}}
  end

  defp apply_focal_point(acc) do
    acc
  end

  defp focal_gravity(%{x: nil, y: nil}) do
    :center
  end

  defp focal_gravity(%{x: x, y: y}) do
    {:focal, x || 0.5, y || 0.5}
  end

  defp slack_gravity(gravity, %{x: nil, y: nil}) do
    gravity
  end

  defp slack_gravity(gravity, %{x: x, y: y}) do
    {edge_x, edge_y} = Map.fetch!(@gravity_fractions, gravity)
    {:xy, x || edge_x, y || edge_y}
  end

  # Order matches the Cloudflare provider's canonical order (which
  # in turn mirrors Sharp); the normaliser will re-sort as needed.
  defp append_in_canonical_order(pipeline, acc) do
    [
      find_one(acc.appended, Operations.Orientation),
      find_one(acc.appended, Operations.Rotate),
      find_one(acc.appended, Operations.Trim),
      find_one(acc.appended, Operations.Flip),
      acc.resize,
      find_one(acc.appended, Operations.Background),
      scaled_border(acc),
      acc.adjust,
      find_one(acc.appended, Operations.Enhance),
      find_one(acc.appended, Operations.Colorspace),
      find_one(acc.appended, Operations.Sepia),
      find_one(acc.appended, Operations.Tint),
      find_one(acc.appended, Operations.Posterize),
      scaled_pixelate(acc),
      find_one(acc.appended, Operations.Sharpen),
      find_one(acc.appended, Operations.Blur),
      find_one(acc.appended, Operations.Vignette),
      find_one(acc.appended, Operations.Fade),
      find_one(acc.appended, Operations.Rounded),
      find_one(acc.appended, Operations.DropShadow),
      find_one(acc.appended, Operations.Opacity),
      acc.draw_layer
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.reduce(pipeline, &Pipeline.append(&2, &1))
  end

  # `dpr` scales a border with the image.
  defp scaled_border(acc) do
    case find_one(acc.appended, Operations.Border) do
      %Operations.Border{} = border -> Operations.Border.scale(border, acc.output.dpr)
      nil -> nil
    end
  end

  # `dpr` enlarges the blocks with the image.
  defp scaled_pixelate(acc) do
    case find_one(acc.appended, Operations.Pixelate) do
      %Operations.Pixelate{scale: scale} = pixelate -> %{pixelate | scale: scale / acc.output.dpr}
      nil -> nil
    end
  end

  # A block of nothing stays too small to see at any `dpr`.
  defp block_size(block) when block > 0 do
    block
    |> max(@smallest_block)
    |> min(@largest_block)
  end

  defp block_size(_none) do
    @smallest_block
  end

  defp find_one(appended, module) do
    Enum.find(appended, fn operation -> operation.__struct__ == module end)
  end

  defp ensure_resize(nil) do
    %Operations.Resize{max_side: @max_side}
  end

  defp ensure_resize(%Operations.Resize{} = resize) do
    resize
  end

  defp ensure_adjust(nil) do
    %Operations.Adjust{method: :display_p3}
  end

  defp ensure_adjust(%Operations.Adjust{} = adjust) do
    adjust
  end

  # Degrees as an integer or a decimal, either sign.
  defp parse_degrees(key, value) when is_binary(value) do
    parse_number(key, value)
  end

  defp orientation_value("90") do
    {:ok, 6}
  end

  defp orientation_value("180") do
    {:ok, 3}
  end

  defp orientation_value("270") do
    {:ok, 8}
  end

  defp orientation_value(value) do
    parse_int_in_range_value(value, 1..8)
  end

  defp replace_or_append(appended, %module{} = operation) do
    case Enum.find_index(appended, fn existing -> existing.__struct__ == module end) do
      nil -> appended ++ [operation]
      index -> List.replace_at(appended, index, operation)
    end
  end

  # imgix colours are a keyword or hex, `RGB`, `ARGB`, `RRGGBB` or
  # `AARRGGBB`: the alpha comes first, where `Image` takes it last.
  defp imgix_color(key, "#" <> value) do
    imgix_color(key, value)
  end

  defp imgix_color(key, value) do
    color = if(hex?(value), do: hex_color(value), else: value)

    case Color.new(color) do
      {:ok, _color} -> {:ok, color}
      {:error, _reason} -> {:error, invalid(key, value)}
    end
  end

  defp hex_color(<<a, r, g, b>>) do
    <<?#, r, r, g, g, b, b, a, a>>
  end

  defp hex_color(<<a1, a2, rgb::binary-size(6)>>) do
    <<?#, rgb::binary, a1, a2>>
  end

  defp hex_color(value) do
    "#" <> value
  end

  defp hex?(value) do
    byte_size(value) in [3, 4, 6, 8] and String.match?(value, ~r/\A[0-9a-fA-F]+\z/)
  end

  # imgix pads `fit=fill` and `fit=fillmax` with `fill-color`, else `bg`,
  # else, with `fill=solid`, transparency. With none of them it does not
  # pad at all: `fill` is `clip` and `fillmax` is `max`.
  defp pad_background(%{resize: %Operations.Resize{} = resize} = acc) do
    case pad_color(acc) do
      nil -> %{acc | resize: unpadded(resize)}
      color -> fill_under_image(%{acc | resize: padded(resize, color)}, color)
    end
  end

  defp pad_background(acc) do
    acc
  end

  # imgix lays a padded image over its padding colour, so `fill-color` fills
  # its transparency too, in place of `bg` (measured on the live CDN,
  # 2026-12-13).
  defp fill_under_image(acc, color) when is_binary(color) do
    if Operations.Resize.pad?(acc.resize) do
      background = %Operations.Background{color: color, jpeg: :drop_opacity}
      %{acc | appended: replace_or_append(acc.appended, background)}
    else
      acc
    end
  end

  defp fill_under_image(acc, _color) do
    acc
  end

  defp padded(resize, color) do
    resize = Operations.Resize.put_background(resize, color)
    place_padding(%{resize | opaque_jpeg_padding?: Operations.Resize.pad?(resize)})
  end

  # imgix rounds the free side of a padded image up, and puts a spare row of
  # padding above the image and a spare column right of it. `crop` does not
  # place the image (measured on the live CDN, 2026-12-12).
  defp place_padding(%Operations.Resize{fit: fit, width: width, height: height} = resize)
       when fit in [:pad, :pad_scale_down] and not is_nil(width) and not is_nil(height) do
    %{resize | y_position: {:center_up, 0}, rounding: :up}
  end

  defp place_padding(resize) do
    resize
  end

  # A crop centred across the image has its spare column after it, and one
  # centred down the image has its spare row before it, as the other CDNs do
  # (measured on the live CDN, 2026-12-13). `crop=faces` falls back to such a
  # crop where it finds no face.
  defp place_crop(%{resize: %Operations.Resize{fit: fit, gravity: gravity} = resize} = acc)
       when fit in [:cover, :crop] and gravity in @centred_across do
    %{acc | resize: %{resize | x_position: {:center_down, 0}}}
  end

  defp place_crop(
         %{resize: %Operations.Resize{fit: fit, gravity: :face, face_fallback: fallback} = resize} =
           acc
       )
       when fit in [:cover, :crop] and fallback in @centred_across do
    %{acc | resize: %{resize | x_position: {:center_down, 0}}}
  end

  # A crop placed by a point rounds a half pixel as a centred one does.
  defp place_crop(%{resize: %Operations.Resize{fit: fit, gravity: {form, _x, _y}} = resize} = acc)
       when fit in [:cover, :crop] and form in [:focal, :xy] do
    %{acc | resize: %{resize | x_position: {:center_down, 0}}}
  end

  defp place_crop(
         %{
           resize:
             %Operations.Resize{fit: fit, gravity: :face, face_fallback: {form, _x, _y}} = resize
         } =
           acc
       )
       when fit in [:cover, :crop] and form in [:focal, :xy] do
    %{acc | resize: %{resize | x_position: {:center_down, 0}}}
  end

  defp place_crop(acc) do
    acc
  end

  # `rot` turns the image in its own frame, which is then padded or extended to
  # the box. Every other fit gives the same image either way, and it is faster
  # to resize first (measured on the live CDN, 2026-12-12).
  defp order_rotation(%{resize: %Operations.Resize{fit: fit}} = acc)
       when fit in [:pad, :pad_scale_down, :pad_extend] do
    appended =
      Enum.map(acc.appended, fn
        %Operations.Rotate{} = rotate -> %{rotate | before_resize: true}
        operation -> operation
      end)

    %{acc | appended: appended}
  end

  defp order_rotation(acc) do
    acc
  end

  defp pad_color(%{fill_color: color}) when is_binary(color) do
    color
  end

  defp pad_color(acc) do
    case find_one(acc.appended, Operations.Background) do
      %Operations.Background{color: color} -> color
      nil -> fill_default(acc.fill)
    end
  end

  defp fill_default(:solid) do
    :transparent
  end

  defp fill_default(nil) do
    nil
  end

  defp unpadded(%Operations.Resize{fit: :pad} = resize) do
    %{resize | fit: :contain}
  end

  defp unpadded(%Operations.Resize{fit: :pad_scale_down} = resize) do
    %{resize | fit: :scale_down}
  end

  defp unpadded(resize) do
    resize
  end

  defp invalid(key, value) do
    Error.new(:invalid_option, "invalid value for imgix option",
      details: %{key: key, value: value}
    )
  end

  # Progressive at any size (measured 2026-12-13).
  defp fm_output(output, "pjpg") do
    %{output | type: :jpeg, progressive: true}
  end

  defp fm_output(output, fm) do
    case Map.fetch(@fm_atoms, fm) do
      {:ok, type} -> %{output | type: type}
      :error -> output
    end
  end

  defp unsupported(key, message) do
    Error.new(:unsupported_option, message, details: %{key: key})
  end

  # A side up to 1 is a fraction of the image's, so `w=1` is its full width.
  defp parse_side(key, value) when is_binary(value) do
    case read_number(value) do
      {:ok, number} when number > 1 -> {:ok, number}
      {:ok, number} when number > 0 -> {:ok, {:relative, number, :nearest}}
      _ -> {:error, invalid(key, value)}
    end
  end

  defp parse_density(value) when is_binary(value) do
    case Number.parse(value) do
      {:ok, number} when number > 0 -> {:ok, min(number, @max_dpr)}
      _ -> {:error, invalid("dpr", value)}
    end
  end

  # The `DPR` hint of `ch=dpr`, or `nil` when there is none or it is not a
  # positive number.
  defp hinted_density(hint) when is_binary(hint) do
    case Number.parse(String.trim(hint)) do
      {:ok, number} when number > 0 -> min(number, @max_hinted_dpr)
      _other -> nil
    end
  end

  defp hinted_density(_hint) do
    nil
  end

  defp parse_pos_integer(key, value) when is_binary(value) do
    case read_number(value) do
      {:ok, integer} when is_integer(integer) and integer > 0 -> {:ok, integer}
      _ -> {:error, invalid(key, value)}
    end
  end

  # Range-bounded integer parser without the {:error, …} wrapping
  # used by the existing helpers — callers wrap themselves so they
  # can vary the error message.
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

  defp rgb_and_alpha(key, color) do
    case Color.new(color) do
      {:ok, %Color.SRGB{r: r, g: g, b: b, alpha: alpha}} ->
        {:ok, [round(r * 255), round(g * 255), round(b * 255)], alpha || 1.0}

      _other ->
        {:error, invalid(key, color)}
    end
  end

  # Parses a hex colour into a 3-element `[r, g, b]` 0..255 list.
  # `Color.new/1` already handles `#abc`, `abc`, `#aabbcc`,
  # `aabbcc`, and rejects garbage; we just need to scale the
  # unit-range floats it returns into the 0..255 range stored on
  # `%Operations.Tint{}` and friends.
  defp parse_hex_rgb(value) when is_binary(value) do
    case Color.new(value) do
      {:ok, %Color.SRGB{r: r, g: g, b: b}} ->
        {:ok, [round(r * 255), round(g * 255), round(b * 255)]}

      _ ->
        :error
    end
  end

  defp parse_hex_rgb(_) do
    :error
  end

  defp parse_non_neg_number(key, value) when is_binary(value) do
    case read_number(value) do
      {:ok, number} when number >= 0 -> {:ok, number}
      _ -> {:error, invalid(key, value)}
    end
  end

  defp parse_number(key, value) when is_binary(value) do
    case read_number(value) do
      {:ok, number} -> {:ok, number}
      :error -> {:error, invalid(key, value)}
    end
  end

  # `sharp` and `con` read a decimal with an exponent, but `+50` and `0x32`
  # as something other than 50, so they are not read here (measured on the
  # live CDN, 2026-12-13).
  defp parse_plain_number(key, value) when is_binary(value) do
    case Number.parse_float(value) do
      {number, ""} -> plain_number(key, value, number)
      _other -> {:error, invalid(key, value)}
    end
  end

  defp plain_number(key, "+" <> _rest = value, _number) do
    {:error, invalid(key, value)}
  end

  defp plain_number(_key, _value, number) do
    {:ok, number}
  end

  # Negative `sat` reads `-5e1` as something other than -50 (measured on the
  # live CDN, 2026-12-13), so it is not read here.
  defp parse_saturation(value) when is_binary(value) do
    case parse_number("sat", value) do
      {:ok, number} when number < 0 -> negative_saturation(value, number)
      result -> result
    end
  end

  defp negative_saturation(value, number) do
    if Regex.match?(~r/[eE]/, value) and not Regex.match?(~r/0[xX]/, value) do
      {:error, invalid("sat", value)}
    else
      {:ok, number}
    end
  end

  # imgix reads most numbers as C's `strtod` does: with spaces around them,
  # a sign, a decimal with an exponent or hexadecimal with a fraction, so
  # `1e2`, `0x64`, `+100` and ` 100.` are each 100 (measured on the live
  # CDN, 2026-12-13). One past a billion is a billion, as `px=1e300` is
  # `px=100` live, and one that is not finite is not read.
  defp read_number(value) do
    trimmed = String.trim(value)

    cond do
      Regex.match?(@decimal_number, trimmed) -> decimal_number(trimmed)
      Regex.match?(@hex_number, trimmed) -> hex_number(trimmed)
      true -> :error
    end
  end

  # `.5` is 0.5 and `100.` and `1.e2` are 100.0 and 100.0, which
  # `Float.parse/1` reads only with a digit on each side of the point.
  defp decimal_number(value) do
    complete =
      value
      |> String.replace(~r/\A([+-]?)\./, "\\g{1}0.")
      |> String.replace(~r/\.(?![0-9])/, ".0")

    case Number.parse_finite_float(complete) do
      {number, ""} -> bounded_number(number)
      _not_finite -> :error
    end
  end

  defp hex_number(value) do
    [_whole, sign, digits | fraction] = Regex.run(@hex_number, value)
    number = String.to_integer(digits, 16) + hex_fraction(fraction)

    if sign == "-" do
      bounded_number(-number)
    else
      bounded_number(number)
    end
  end

  defp hex_fraction([digits]) when digits != "" do
    String.to_integer(digits, 16) / 16 ** String.length(digits)
  end

  defp hex_fraction(_none) do
    0
  end

  defp bounded_number(number) do
    number = min(max(number, -@largest_number), @largest_number)

    if number == trunc(number) do
      {:ok, trunc(number)}
    else
      {:ok, number}
    end
  end

  # imgix blurs by a gaussian of sigma `n / 10` whose mask reaches at most
  # 400 pixels, and not at all up to 6 (measured on the live CDN,
  # 2026-12-12). A mask cut off that early, from about 1250, spreads less,
  # so the sigma with the same spread stands in for it.
  defp blur_sigma(n) when n <= 6 do
    0.0
  end

  defp blur_sigma(n) do
    sigma = min(n, 2000) / 10
    reach = 400 / sigma
    density = :math.exp(-reach * reach / 2) / :math.sqrt(2 * :math.pi())
    sigma * :math.sqrt(1 - 2 * reach * density / :math.erf(reach / :math.sqrt(2)))
  end

  # A focal point outside 0..1 is at the nearest edge (measured on the live
  # CDN, 2026-12-13).
  defp parse_unit_float(key, value) when is_binary(value) do
    case read_number(value) do
      {:ok, number} -> {:ok, min(max(number, 0), 1) / 1}
      :error -> {:error, invalid(key, value)}
    end
  end

  # ---------- per-key parsers ----------
  # Resize / sizing ---------------------------------------------------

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

  # A `DPR` hint that `ch=dpr` took is the density whatever `dpr` says.
  defp apply_entry("dpr", _value, %{hinted_dpr?: true} = acc, _strict?) do
    {:ok, acc}
  end

  defp apply_entry("dpr", value, acc, _strict?) do
    with {:ok, dpr} <- parse_density(value) do
      {:ok, put_density(acc, dpr)}
    end
  end

  # `ch` names the client hints to read, in any case, and a name imgix does
  # not know is ignored, as on the live CDN.
  defp apply_entry("ch", value, acc, _strict?) do
    hints =
      value
      |> String.downcase()
      |> String.split(",")
      |> Enum.map(&String.trim/1)
      |> Enum.uniq()

    {:ok, Enum.reduce(hints, acc, &read_hint/2)}
  end

  # `fit=facearea` crops to the face, and where no face is found it is
  # `fit=crop` with its `crop` (measured on the live CDN, 2026-12-13). The
  # parameters are applied in sorted order, so `crop` is already set.
  defp apply_entry("fit", "facearea", acc, _strict?) do
    resize = ensure_resize(acc.resize)
    {:ok, %{acc | resize: Map.merge(%{resize | fit: :cover}, face_area(resize.gravity))}}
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

  defp apply_entry("crop", value, acc, _strict?) do
    crops =
      value
      |> String.downcase()
      |> String.split(",")
      |> Enum.map(&String.trim/1)

    if Enum.all?(crops, &(&1 in @crop_values)) do
      {:ok, %{acc | resize: Map.merge(ensure_resize(acc.resize), crop_gravity(crops))}}
    else
      {:error, invalid("crop", value)}
    end
  end

  defp apply_entry("fp-x", value, acc, _strict?) do
    with {:ok, x} <- parse_unit_float("fp-x", value) do
      {:ok, %{acc | focal_point: %{acc.focal_point | x: x}}}
    end
  end

  defp apply_entry("fp-y", value, acc, _strict?) do
    with {:ok, y} <- parse_unit_float("fp-y", value) do
      {:ok, %{acc | focal_point: %{acc.focal_point | y: y}}}
    end
  end

  # Output / format --------------------------------------------------

  defp apply_entry("q", value, acc, _strict?) do
    with {:ok, quality} <- parse_pos_integer("q", value) do
      if quality in 1..100 do
        {:ok, %{acc | quality_given?: true, output: %{acc.output | quality: quality}}}
      else
        {:error, invalid("q", value)}
      end
    end
  end

  # imgix reads `fm` in any case, and ignores a format it does not know
  # (measured on the live CDN, 2026-12-13).
  defp apply_entry("fm", value, acc, _strict?) do
    fm = String.downcase(value)

    if fm in @unsupported_fm do
      {:error, unsupported("fm", "imgix fm=#{fm} is not supported")}
    else
      {:ok, %{acc | output: fm_output(acc.output, fm)}}
    end
  end

  # `frame=1` serves the first frame of an animation, the only value imgix
  # documents; any other is ignored, as imgix ignores a value it does not know.
  defp apply_entry("frame", "1", acc, _strict?) do
    {:ok, %{acc | output: %{acc.output | frame: 1}}}
  end

  defp apply_entry("frame", _value, acc, _strict?) do
    {:ok, acc}
  end

  defp apply_entry("auto", value, acc, _strict?) do
    value
    |> String.split(",", trim: true)
    |> Enum.reduce_while({:ok, acc}, fn part, {:ok, acc} ->
      case apply_auto_part(part, acc) do
        {:ok, acc} -> {:cont, {:ok, acc}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  # Effects ----------------------------------------------------------

  defp apply_entry("bg", value, acc, _strict?) when is_binary(value) and value != "" do
    with {:ok, color} <- imgix_color("bg", value) do
      operation = %Operations.Background{color: color, jpeg: :drop_opacity}
      {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}
    end
  end

  defp apply_entry("fill", "solid", acc, _strict?) do
    {:ok, %{acc | fill: :solid}}
  end

  defp apply_entry("fill", value, _acc, _strict?) when value in ["blur", "gen"] do
    {:error, unsupported("fill", "imgix fill=#{value} is not supported")}
  end

  defp apply_entry("fill", value, _acc, _strict?) do
    {:error, invalid("fill", value)}
  end

  defp apply_entry("fill-color", value, acc, _strict?) when is_binary(value) and value != "" do
    with {:ok, color} <- imgix_color("fill-color", value) do
      {:ok, %{acc | fill_color: color}}
    end
  end

  defp apply_entry("blur", value, acc, _strict?) do
    with {:ok, n} <- parse_non_neg_number("blur", value) do
      operation = %Operations.Blur{
        sigma: blur_sigma(n),
        mask: :full,
        light: :linear,
        edges: :mirror
      }

      {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}
    end
  end

  # A negative `sharp` takes the difference away, which blurs: `sharp=-50` is
  # a gaussian of sigma 1.7 (measured on the live CDN, 2026-12-13).
  defp apply_entry("sharp", value, acc, _strict?) do
    with {:ok, n} <- parse_plain_number("sharp", value) do
      operation = %Operations.Sharpen{
        method: :unsharp_mask,
        sigma: 1.7,
        amount: min(max(n / 50, -1000.0), 1000.0),
        light: :linear,
        alpha: :keep
      }

      {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}
    end
  end

  defp apply_entry("bri", value, acc, _strict?) do
    adjust(:brightness, value, acc, "bri")
  end

  defp apply_entry("con", value, acc, _strict?) do
    adjust(:contrast, value, acc, "con")
  end

  defp apply_entry("sat", value, acc, _strict?) do
    adjust(:saturation, value, acc, "sat")
  end

  defp apply_entry("gam", value, acc, _strict?) do
    adjust(:gamma, value, acc, "gam")
  end

  # Geometry ---------------------------------------------------------

  defp apply_entry("flip", value, acc, _strict?) do
    case Map.fetch(@flip_atoms, value) do
      {:ok, direction} ->
        operation = %Operations.Flip{direction: direction}
        {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}

      :error ->
        {:error, invalid("flip", value)}
    end
  end

  # imgix rotates counter-clockwise by any angle, then zooms so the
  # rotated image fills the original frame with no corner exposed.
  defp apply_entry("rot", value, acc, _strict?) do
    with {:ok, degrees} <- parse_degrees("rot", value) do
      operation = %Operations.Rotate{
        angle: Operations.Rotate.normalise_angle(-degrees),
        zoom: true
      }

      {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}
    end
  end

  defp apply_entry("trim", "auto", acc, _strict?) do
    operation = %Operations.Trim{mode: :border}
    {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}
  end

  defp apply_entry("trim", "color", acc, _strict?) do
    operation = %Operations.Trim{mode: :border}
    {:ok, %{acc | appended: replace_or_append(acc.appended, operation), trim_by_color?: true}}
  end

  defp apply_entry("trim", value, _acc, _strict?) do
    {:error, invalid("trim", value)}
  end

  # `trimcolor` is the colour `trim=color` trims (the parameters are
  # applied in sorted order, so `trim` has been seen); imgix ignores it
  # with any other `trim`.
  defp apply_entry("trimcolor", value, %{trim_by_color?: true} = acc, _strict?) do
    case parse_hex_rgb(value) do
      {:ok, rgb} ->
        appended =
          Enum.map(acc.appended, fn
            %Operations.Trim{} = trim -> %{trim | color: rgb}
            operation -> operation
          end)

        {:ok, %{acc | appended: appended}}

      :error ->
        {:error, invalid("trimcolor", value)}
    end
  end

  defp apply_entry("trimcolor", _value, acc, _strict?) do
    {:ok, acc}
  end

  defp apply_entry("border", value, acc, _strict?) do
    with {:ok, width, color} <- border_parts(value),
         {:ok, width} <- width_of_border(width, value),
         {:ok, color} <- border_color(color, value) do
      operation = %Operations.Border{
        color: color,
        top: width,
        right: width,
        bottom: width,
        left: width,
        placement: :inside,
        gamut: :display_p3,
        order: :after_effects
      }

      {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}
    end
  end

  # Colorspace -------------------------------------------------------

  defp apply_entry("cs", value, acc, _strict?) do
    cs = String.downcase(value)

    case Map.fetch(@cs_to_target, cs) do
      {:ok, target} ->
        operation = %Operations.Colorspace{target: target}
        {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}

      :error ->
        {:ok, acc}
    end
  end

  # imgix `monochrome=<color>` lays a colour over the luminance, as much of
  # it as the alpha of the colour says.
  defp apply_entry("monochrome", value, acc, _strict?) do
    with {:ok, color} <- imgix_color("monochrome", value),
         {:ok, rgb, alpha} <- rgb_and_alpha("monochrome", color) do
      operation = %Operations.Tint{method: :display_p3, color: rgb, strength: alpha}
      {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}
    end
  end

  # imgix `sepia=N` is a percentage. imgix documents 0 to 100, goes on in the
  # same direction above it, and does nothing below it. `sepia=+50`, which
  # arrives as " 50", is 50 (measured on the live CDN, 2026-12-13).
  defp apply_entry("sepia", value, acc, _strict?) do
    with {:ok, percent} <- parse_number("sepia", value) do
      operation = %Operations.Sepia{method: :display_p3, strength: max(percent, 0) / 100}
      {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}
    end
  end

  # imgix `px=N` is the pixelate block size in pixels, to a decimal. A
  # size over 100 is read as 100, and one of 1 or less leaves the image
  # as it is, unless `dpr` enlarges it: see `scaled_pixelate/1`.
  defp apply_entry("px", value, acc, _strict?) do
    case read_number(value) do
      {:ok, block} ->
        operation = %Operations.Pixelate{scale: 1 / block_size(block), method: :center}
        {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}

      _other ->
        {:error, invalid("px", value)}
    end
  end

  # imgix `orient=N` (also written `or=N`) replaces the image's EXIF
  # orientation before it is turned upright. `N` is an EXIF orientation
  # (1..8) or the degree alias 90, 180 or 270 (orientations 6, 3, 8).
  defp apply_entry(key, value, acc, _strict?) when key in ["orient", "or"] do
    case orientation_value(value) do
      {:ok, n} ->
        operation = %Operations.Orientation{value: n}
        {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}

      :error ->
        {:error, invalid(key, value)}
    end
  end

  # Overlays ---------------------------------------------------------

  # Every other key ---------------------------------------------------

  defp apply_entry(key, _value, acc, strict?) do
    if strict? and imgix_parameter?(key) do
      {:error, unsupported(key, "imgix `#{key}` is not supported")}
    else
      Logger.debug(fn -> "image_plug: ignoring query parameter #{inspect(key)}" end)
      {:ok, acc}
    end
  end

  # Each hint `ch` names makes the response vary on its header, whether or
  # not the request had one, in the order `ch` names them (measured on the
  # live CDN, 2026-12-13).
  defp read_hint("dpr", acc) do
    acc = vary_on(acc, "DPR")

    case hinted_density(acc.hints.client_dpr) do
      nil -> acc
      dpr -> %{put_density(acc, dpr) | hinted_dpr?: true}
    end
  end

  defp read_hint("width", acc) do
    %{vary_on(acc, "Width") | width_hint: hinted_width(acc.hints.client_width)}
  end

  # `Save-Data: on`, in lower case, is `auto=compress`, to the byte.
  defp read_hint("save-data", acc) do
    acc = vary_on(acc, "Save-Data")

    if saving_data?(acc.hints.save_data) do
      compress(acc)
    else
      acc
    end
  end

  defp read_hint(_unknown, acc) do
    acc
  end

  defp vary_on(acc, header) do
    %{acc | vary: acc.vary ++ [header]}
  end

  defp saving_data?(value) when is_binary(value) do
    String.trim(value) == "on"
  end

  defp saving_data?(_value) do
    false
  end

  # A `Width` hint is a whole number, read as `w` is: `1` is the whole width
  # and `0` is ignored here (the live CDN serves 1x1, as for `w=0`).
  defp hinted_width(hint) when is_binary(hint) do
    trimmed = String.trim(hint)

    if Regex.match?(@whole_number, trimmed) do
      hinted_side(parse_side("w", trimmed))
    end
  end

  defp hinted_width(_hint) do
    nil
  end

  defp hinted_side({:ok, side}) do
    side
  end

  defp hinted_side({:error, _reason}) do
    nil
  end

  defp compress(acc) do
    output = %{acc.output | compression: :fast, compress_png: true}
    %{acc | compressed?: true, output: output}
  end

  # `auto=compress` writes quality 45 unless `q` is given.
  defp compressed_quality(%{compressed?: true, quality_given?: false} = acc) do
    %{acc | output: %{acc.output | quality: @compressed_quality}}
  end

  defp compressed_quality(acc) do
    acc
  end

  # The `Width` hint takes the place of `w`, and of no size at all, but not
  # of `h` alone. It is the width in pixels, which `dpr` does not scale, so
  # it is stored divided by the density.
  defp apply_width_hint(%{width_hint: nil} = acc) do
    acc
  end

  defp apply_width_hint(%{width_hint: hint, resize: resize} = acc) do
    resize = ensure_resize(resize)

    if is_nil(resize.width) and not is_nil(resize.height) do
      acc
    else
      %{acc | resize: %{resize | width: unscaled_width(hint, resize.dpr)}}
    end
  end

  defp unscaled_width(side, dpr) when is_number(side) do
    side / dpr
  end

  defp unscaled_width(relative, _dpr) do
    relative
  end

  defp put_density(acc, dpr) do
    resize = Map.put(ensure_resize(acc.resize), :dpr, dpr)
    %{acc | resize: resize, output: %{acc.output | dpr: dpr}}
  end

  defp face_area(:face) do
    %{}
  end

  defp face_area(gravity) do
    %{gravity: :face, face_fallback: gravity}
  end

  defp crop_gravity(crops) do
    gravity = crop_position(crops)

    if "faces" in crops do
      %{gravity: :face, face_fallback: gravity}
    else
      %{gravity: gravity}
    end
  end

  defp crop_position(crops) do
    cond do
      "entropy" in crops or "edges" in crops ->
        :auto

      "focalpoint" in crops ->
        :focalpoint

      true ->
        Map.fetch!(
          @edges_to_gravity,
          {crop_edge(crops, "top", "bottom"), crop_edge(crops, "left", "right")}
        )
    end
  end

  defp crop_edge(crops, first, second) do
    Enum.find([first, second], &(&1 in crops))
  end

  defp imgix_parameter?(key) do
    {name, _index} = split_index(key)
    name in @unimplemented or Regex.match?(@family, name)
  end

  # ---------- helpers used by per-key clauses ----------

  defp apply_auto_part("format", acc) do
    {:ok, %{acc | output: %{acc.output | type: :auto}}}
  end

  defp apply_auto_part("compress", acc) do
    {:ok, compress(acc)}
  end

  # `auto=enhance` adds an Enhance operation (luminance equalisation +
  # mild saturation + sharpen). Approximation; imgix's hosted
  # version is ML-driven.
  defp apply_auto_part("enhance", acc) do
    operation = %Operations.Enhance{}
    {:ok, %{acc | appended: replace_or_append(acc.appended, operation)}}
  end

  defp apply_auto_part(other, _acc) do
    case Map.fetch(@unsupported_auto, other) do
      {:ok, message} -> {:error, unsupported("auto=#{other}", message)}
      :error -> {:error, invalid("auto", other)}
    end
  end

  # imgix reads decimals, and goes on beyond the -100 to 100 of its
  # documentation (measured on the live CDN, 2026-12-12).
  defp adjust(field, value, acc, key) do
    with {:ok, percent} <- adjust_number(key, value) do
      adjust = Map.put(ensure_adjust(acc.adjust), field, 1 + percent / 100)
      {:ok, %{acc | adjust: adjust}}
    end
  end

  defp adjust_number("con", value) do
    parse_plain_number("con", value)
  end

  defp adjust_number("sat", value) do
    parse_saturation(value)
  end

  defp adjust_number(key, value) do
    parse_number(key, value)
  end

  defp border_parts(value) do
    case String.split(value, ",") do
      [width, color] -> width_and_color(Regex.match?(@border_width, width), width, color, value)
      [_value] -> parts_without_comma(Regex.run(@border_without_comma, value), value)
      _parts -> {:error, invalid("border", value)}
    end
  end

  defp width_and_color(true, width, color, _value) do
    {:ok, width, color}
  end

  defp width_and_color(false, _width, _color, value) do
    {:error, invalid("border", value)}
  end

  defp parts_without_comma([_match, width, color], _value) do
    {:ok, width, color}
  end

  defp parts_without_comma(nil, value) do
    {:error, invalid("border", value)}
  end

  # The width is digits with at most one decimal point, which may come first
  # or last.
  defp width_of_border(width, value) do
    if String.contains?(width, ".") do
      decimal_border_width(Number.parse_finite_float("0" <> width <> "0"), value)
    else
      whole_border_width(String.to_integer(width), value)
    end
  end

  defp decimal_border_width({number, ""}, _value) when number > 1 do
    {:ok, number}
  end

  defp decimal_border_width({number, ""}, _value) when number > 0 do
    {:ok, {:relative, number}}
  end

  defp decimal_border_width(_parsed, value) do
    {:error, invalid("border", value)}
  end

  defp whole_border_width(0, value) do
    {:error, invalid("border", value)}
  end

  defp whole_border_width(width, _value) do
    {:ok, width}
  end

  defp border_color(color, value) do
    if Regex.match?(@border_color, color) do
      {:ok, readable_border_color(color)}
    else
      {:error, invalid("border", value)}
    end
  end

  defp readable_border_color(color) do
    case imgix_color("border", String.downcase(color)) do
      {:ok, color} -> color
      {:error, _exception} -> "#000000"
    end
  end
end
