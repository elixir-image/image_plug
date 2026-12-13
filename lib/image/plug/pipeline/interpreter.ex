defmodule Image.Plug.Pipeline.Interpreter do
  @moduledoc """
  Executes a normalised pipeline against an open `Vix.Vips.Image`.

  The interpreter is a single `Enum.reduce_while/3` over the operation list
  with one `apply_operation/2` clause per operation kind. There is no implicit
  reordering — `Image.Plug.Pipeline.Normaliser` runs first, so the
  operations arrive in canonical order with no-operations already folded away.

  """

  alias Image.Plug.{Error, Pipeline, SourceFormat}

  alias Image.Plug.Pipeline.{
    Chain,
    ColorProfile,
    DisplayP3Adjust,
    EncodedAdjust,
    Encoder,
    Frames,
    HslAdjust,
    Operations,
    ProminentColor,
    SepiaTone,
    ShrinkOnLoad
  }

  # libvips' largest coordinate, which it uses itself for the side of a
  # thumbnail box that is not constrained.
  @unbounded 10_000_000

  # The largest image, in pixels, to scale up to and then crop. A larger one
  # takes libvips seconds even when the crop is small, so the image is
  # cropped first.
  @crop_after_resize 25_000_000

  # Fits that pad the image to the box.
  @pad_fits [:pad, :pad_scale_down, :pad_unscaled, :pad_extract]

  # Those that keep the whole image, and the one that extends its edges.
  @whole_fits [:pad, :pad_scale_down, :pad_unscaled, :pad_extend]

  # Colour spaces `Image.to_colorspace/3` reaches by an ICC profile of its own.
  @profile_targets [:adobe_rgb, :apple_rgb]

  # The gravities that place the box of `:extract` by its edges.
  @compass [
    :center,
    :north,
    :south,
    :east,
    :west,
    :north_east,
    :north_west,
    :south_east,
    :south_west
  ]

  # Fits that keep the whole image inside the box.
  @fit_within [:contain, :scale_down, :pad, :pad_scale_down, :scale_up, :pad_extend]

  # The fit that scales the whole image as a pad fit does, without the
  # padding.
  @unpadded %{pad: :contain, pad_scale_down: :scale_down, pad_extend: :contain}

  # The least and the most that `Image.shift_color/2` gets as its threshold. The
  # a and b of a grey pixel are not exactly 0 once it is in Lab.
  @least_threshold 0.2
  @most_threshold 1000

  @doc """
  Runs the pipeline.

  ### Arguments

  * `pipeline` is a normalised `Image.Plug.Pipeline` struct.

  * `image` is an open `Vix.Vips.Image`.

  * `options` is a keyword list of context the interpreter may
    need for operations that reference external resources.

  ### Options

  * `:resolve_layer_source` — a 1-arity function
    `fn %Image.Plug.Source{} -> {:ok, Vix.Vips.Image.t()} | {:error, term()} end`
    used by the `Image.Plug.Pipeline.Operations.Draw` clause to fetch
    overlay images. The plug passes a closure over its configured
    `Image.Plug.SourceResolver`. If omitted and a Draw operation is
    encountered, the interpreter returns `:invalid_option`.

  * `:max_pixels` — the largest image, in pixels, that an operation may
    produce. An operation that sets the output size (a resize, including
    `:pad`, a border, a rotation, or an overlay's size) is refused
    with `:output_too_large` before libvips runs it when its
    projected output is larger. Any other operation is refused if its output
    grew past the limit. Operations that keep or reduce the size are not
    refused, so a large source can still be served or downscaled,
    unless there are so many that the image would have to be computed
    into memory between them (see `Image.Plug.Pipeline.Chain`).
    Omit it (the default) for no limit but that of libvips, which is
    10 000 000 pixels a side.

  * `:output_format` — the format the result will be encoded in, such as
    `:jpeg`, for a rotation whose `:jpeg_corners` apply only to JPEG.
    Omit it (the default) to leave the corners transparent.

  ### Returns

  * `{:ok, image}` on success.

  * `{:error, %Image.Plug.Error{tag: :output_too_large}}` when an operation
    would exceed `:max_pixels`, or

  * `{:error, %Image.Plug.Error{}}` on the first failed operation.

  ### Example

      iex> alias Image.Plug.Pipeline
      iex> pipeline = Pipeline.append(Pipeline.new(), %Pipeline.Operations.Resize{width: 50})
      iex> {:ok, image} = Pipeline.Interpreter.execute(pipeline, Image.new!(200, 100))
      iex> {Image.width(image), Image.height(image)}
      {50, 25}

  """
  @spec execute(Pipeline.t(), Vix.Vips.Image.t(), keyword()) ::
          {:ok, Vix.Vips.Image.t()} | {:error, Error.t()}
  def execute(pipeline, image, options \\ [])

  def execute(%Pipeline{} = pipeline, %Vix.Vips.Image{} = image, options)
      when is_list(options) do
    if Frames.animated?(image) do
      execute_frames(pipeline, image, options)
    else
      execute_still(pipeline, image, options)
    end
  end

  # Each frame of an animation runs the whole pipeline as an image of its
  # own, with an equal share of `:max_pixels`. The first frame is run alone
  # first, for the size every frame must come out at; libvips computes only
  # what an operation that looks at the pixels (trim, faces) needs for that.
  # When a frame comes out another size (a trim that differs between
  # frames), the first frame is served rather than a broken animation.
  defp execute_frames(pipeline, image, options) do
    # Only a still is opened shrunk.
    frame_options =
      options
      |> Keyword.delete(:source_size)
      |> frame_budget(div(Image.height(image), Frames.frame_height(image)))

    with {:ok, first} <- Frames.first(image),
         {:ok, first_result} <- execute_still(pipeline, first, frame_options) do
      size = Image.shape(first_result)

      image
      |> Image.map_join_pages(&same_size(execute_still(pipeline, &1, frame_options), size))
      |> joined_frames(first_result)
    end
  end

  defp frame_budget(options, frames) do
    case Keyword.fetch(options, :max_pixels) do
      {:ok, max_pixels} when is_integer(max_pixels) ->
        Keyword.put(options, :max_pixels, max(div(max_pixels, frames), 1))

      _unlimited ->
        options
    end
  end

  defp same_size({:ok, result} = success, size) do
    if Image.shape(result) == size do
      success
    else
      {:error, :frame_size}
    end
  end

  defp same_size({:error, _} = error, _size) do
    error
  end

  defp joined_frames({:ok, _joined} = success, _first_result) do
    success
  end

  defp joined_frames({:error, %Image.Error{value: {_frame, :frame_size}}}, first_result) do
    {:ok, first_result}
  end

  defp joined_frames({:error, %Image.Error{value: {_frame, %Error{} = error}}}, _first_result) do
    {:error, error}
  end

  defp joined_frames({:error, reason}, _first_result) do
    {:error, operation_error("frames", reason)}
  end

  defp execute_still(%Pipeline{operations: operations, output: output}, image, options) do
    {overrides, rest} = Enum.split_with(operations, &match?(%Operations.Orientation{}, &1))
    override = List.last(overrides)
    source_size = upright_source_size(image, override, Keyword.get(options, :source_size))

    with {:ok, upright} <- orient_upright(image, override),
         {:ok, prepared} <- prepare_profile(upright, output.color_profile),
         {:ok, rest, prepared} <- from_shrunk_source(rest, prepared, source_size) do
      rest
      |> Enum.flat_map(&split_layers/1)
      |> run_operations(prepared, Keyword.put(options, :color_profile, output.color_profile))
    end
  end

  defp upright_source_size(_image, _override, nil) do
    nil
  end

  defp upright_source_size(_image, %Operations.Orientation{value: value}, size) do
    ShrinkOnLoad.upright_size(size, value)
  end

  defp upright_source_size(image, nil, size) do
    case Vix.Vips.Image.header_value(image, "orientation") do
      {:ok, orientation} -> ShrinkOnLoad.upright_size(size, orientation)
      _untagged -> size
    end
  end

  # A source opened shrunk (see `Image.Plug.Pipeline.ShrinkOnLoad`) is
  # scaled to the size the first resize would scale the whole source to,
  # worked out on a stand-in of the source's own size. The resize then runs
  # on it with its sides in pixels of the source, so it scales nothing and
  # only pads or places the image, and the output is the size it would be.
  # A background before the resize, which `ShrinkOnLoad` allows only for an
  # opaque source, changes nothing in it, and runs on the scaled image.
  defp from_shrunk_source(operations, image, size) when is_tuple(size) do
    {backgrounds, rest} = Enum.split_while(operations, &match?(%Operations.Background{}, &1))

    with {:ok, rest, image} <- from_shrunk_resize(rest, image, size) do
      {:ok, backgrounds ++ rest, image}
    end
  end

  defp from_shrunk_source(operations, image, _size) do
    {:ok, operations, image}
  end

  defp from_shrunk_resize([%Operations.Resize{} = resize | rest] = operations, image, size) do
    if {Image.width(image), Image.height(image)} == size do
      {:ok, operations, image}
    else
      prescale(resize, rest, image, size)
    end
  end

  defp from_shrunk_resize(operations, image, _size) do
    {:ok, operations, image}
  end

  defp prescale(resize, rest, image, size) do
    prescaled =
      with {:ok, stand_in} <- stand_in(size),
           {:ok, absolute} <- absolute_resize(resize, stand_in),
           {:ok, {scaled_width, scaled_height}} <- scaled_size(resize, size),
           {:ok, scaled} <- prescaled(image, scaled_width, scaled_height) do
        {:ok, [absolute | rest], scaled}
      end

    shrunk_source_error(prescaled, size)
  end

  defp shrunk_source_error(:error, size) do
    {:error,
     Error.new(:pipeline_failed, "the resize of a source opened shrunk could not be sized",
       details: %{source_size: size}
     )}
  end

  defp shrunk_source_error(result, _size) do
    result
  end

  defp prescaled(image, width, height) do
    case Image.thumbnail(image, "#{width}x#{height}", fit: :fill) do
      {:ok, _scaled} = success -> success
      {:error, reason} -> {:error, thumbnail_error(reason)}
    end
  end

  @doc false
  # The size `resize` scales the whole of an image of `size` to, before any
  # padding or cut, worked out on a stand-in that libvips never computes.
  # `:error` for a resize that does not scale the whole image.
  @spec scaled_size(Operations.Resize.t(), {pos_integer(), pos_integer()}) ::
          {:ok, {pos_integer(), pos_integer()}} | :error
  def scaled_size(%Operations.Resize{fit: fit, width: width, height: height} = resize, size)
      when fit in [:cover, :crop] and not is_nil(width) and not is_nil(height) do
    with {:ok, stand_in} <- stand_in(size),
         {:ok, absolute} <- absolute_resize(resize, stand_in) do
      covering_size(absolute, stand_in)
    end
  end

  def scaled_size(%Operations.Resize{fit: fit} = resize, size) do
    unpadded = %{resize | fit: Map.get(@unpadded, fit, fit)}

    with {:ok, stand_in} <- stand_in(size),
         {:ok, absolute} <- absolute_resize(unpadded, stand_in) do
      stand_in_size(run_operation(absolute, stand_in, []))
    end
  end

  # A cover placed here scales the image to cover the box and then cuts the
  # box from it: the size is that of the covering image. One rounded down or
  # up is stretched to its rounded box. One too large to make is cut first
  # instead, and is not sized.
  defp covering_size(%Operations.Resize{gravity: gravity} = resize, stand_in) do
    if placed_gravity?(gravity) do
      target = resolve_dimensions(resize, stand_in)
      placed_covering_size(resize, stand_in, target)
    else
      :error
    end
  end

  defp placed_covering_size(%Operations.Resize{rounding: rounding} = resize, stand_in, target)
       when rounding in [:down, :up] do
    {width, height} = rounded_cover(stand_in, target, rounding)

    if rounded_cover?(resize.fit, stand_in, width, height) do
      {:ok, {width, height}}
    else
      :error
    end
  end

  defp placed_covering_size(resize, stand_in, {target_width, target_height} = target) do
    if crop_first?(resize, stand_in, target) do
      :error
    else
      dimensions = "#{target_width}x#{target_height}"

      {dimensions, options} =
        thumbnail_request(resize, stand_in, target_width, target_height, dimensions)

      stand_in_size(Image.thumbnail(stand_in, dimensions, options))
    end
  end

  defp stand_in_size({:ok, scaled}) do
    {:ok, {Image.width(scaled), Image.height(scaled)}}
  end

  defp stand_in_size({:error, _reason}) do
    :error
  end

  # An image of the source's size whose pixels are never computed.
  defp stand_in({width, height}) do
    case Vix.Vips.Operation.black(width, height, bands: 3) do
      {:ok, _image} = success -> success
      {:error, _reason} -> :error
    end
  end

  # The resize with its sides, offsets and percentage in pixels of the
  # source, so that it means the same on an image of another size.
  defp absolute_resize(%Operations.Resize{size_pct: pct} = resize, stand_in)
       when is_number(pct) and pct > 0 do
    case percent_resize(in_pixels(resize, stand_in), stand_in) do
      %Operations.Resize{width: width, height: height} when width < 1 or height < 1 -> :error
      absolute -> {:ok, absolute}
    end
  end

  defp absolute_resize(resize, stand_in) do
    {:ok, in_pixels(resize, stand_in)}
  end

  defp prepare_profile(image, mode) do
    image
    |> ColorProfile.prepare(mode)
    |> color_converted("color profile")
  end

  defp color_converted({:ok, _image} = success, _operation) do
    success
  end

  defp color_converted({:error, reason}, operation) do
    {:error, operation_error(operation, reason)}
  end

  # Whether the image each stage starts from has an alpha band is kept for
  # `Operations.Background`'s `:opaque_fill`. The groups of one stage start
  # from the image the stage does.
  defp run_operations(operations, image, options) do
    Chain.reduce(
      operations,
      image,
      Image.has_alpha?(image),
      &run_in_stage(&1, &2, &3, options),
      Keyword.take(options, [:max_pixels])
    )
  end

  defp run_in_stage(%Operations.Stage{group?: false}, image, _input_alpha?, _options) do
    {:ok, image, Image.has_alpha?(image)}
  end

  defp run_in_stage(operation, image, input_alpha?, options) do
    options = Keyword.put(options, :input_alpha?, input_alpha?)

    case run_operation(operation, image, options) do
      {:ok, result} -> {:ok, result, input_alpha?}
      {:error, _reason} = error -> error
    end
  end

  # A URL may ask for any number of layers, so each is drawn by an operation of its
  # own, for `Chain` to count.
  defp split_layers(%Operations.Draw{layers: [_, _ | _] = layers}) do
    Enum.map(layers, &%Operations.Draw{layers: [&1]})
  end

  defp split_layers(operation) do
    [operation]
  end

  # The CDNs turn an image upright from its EXIF orientation before
  # transforming it, so every operation (and the size a resize computes) sees
  # the picture as it is meant to be viewed. An `Operations.Orientation`
  # replaces the image's own orientation first; orientation 1 leaves
  # the pixels as they are stored.
  defp orient_upright(image, nil) do
    autorotate(image)
  end

  defp orient_upright(image, %Operations.Orientation{value: value}) do
    case Image.set_orientation(image, value) do
      {:ok, overridden} -> autorotate(overridden)
      {:error, reason} -> {:error, operation_error("orientation", reason)}
    end
  end

  defp autorotate(image) do
    case Vix.Vips.Image.header_value(image, "orientation") do
      {:ok, orientation} when orientation in 2..8 -> rotate_upright(image)
      _upright_or_untagged -> {:ok, image}
    end
  end

  defp rotate_upright(image) do
    case Image.autorotate(image) do
      {:ok, {upright, _flags}} -> {:ok, upright}
      {:error, reason} -> {:error, operation_error("orientation", reason)}
    end
  end

  # Runs one operation between two pixel-limit checks. The first refuses an
  # operation whose projected output is over `:max_pixels` before libvips
  # sees it. The second is a backstop for growth the projection does
  # not model: it refuses any operation whose actual output grew past the
  # limit. Both read only image headers, so neither forces libvips to
  # compute pixels.
  defp run_operation(operation, image, options) do
    max_pixels = Keyword.get(options, :max_pixels)

    with {:ok, operation} <- largest_size(operation, image, options),
         {:ok, operation} <- upscale_policy(operation, image),
         :ok <- check_projected(projected_dimensions(operation, image), max_pixels, operation),
         {:ok, result} <- apply_op_in_values(operation, image, options),
         :ok <- check_growth(image, result, max_pixels, operation) do
      {:ok, result}
    end
  end

  # `Image` takes a colour as sRGB and converts it to the profile of the image.
  # A CDN that keeps the profile writes it as it is, and compares it so.
  defp apply_op_in_values(%Operations.Border{gamut: :display_p3} = border, image, options) do
    case DisplayP3Adjust.border_color(border.color, image) do
      {:ok, color} ->
        in_values(image, &apply_operation(%{border | color: color}, &1, options))

      {:error, reason} ->
        {:error, operation_error("colour", reason)}
    end
  end

  defp apply_op_in_values(operation, image, options) do
    if takes_color?(operation) do
      in_values(image, &apply_operation(operation, &1, options))
    else
      apply_operation(operation, image, options)
    end
  end

  # White, black and transparent are the same in every profile.
  defp takes_color?(%Operations.Resize{background: color}) do
    is_binary(color)
  end

  defp takes_color?(%Operations.Rotate{opaque_corners: color}) do
    is_binary(color)
  end

  defp takes_color?(%Operations.Trim{color: color}) do
    not is_nil(color)
  end

  defp takes_color?(%Operations.DropShadow{color: color}) do
    color != [0, 0, 0]
  end

  # A shift works in sRGB, so it converts the image first.
  defp takes_color?(%Operations.ReplaceColor{method: method}) do
    method != :shift
  end

  # This one converts its colour to the profile of the image.
  defp takes_color?(%Operations.Tint{method: :display_p3}) do
    false
  end

  defp takes_color?(%module{}) do
    module in [Operations.Background, Operations.Border, Operations.Tint]
  end

  # Runs `function` on the image with its values taken as sRGB, and puts its
  # profile back on the result. No pixel changes on the way.
  defp in_values(image, function) do
    case ColorProfile.assume_srgb(image) do
      {:ok, ^image} -> function.(image)
      {:ok, assumed} -> with_profile_of(image, function.(assumed))
      {:error, reason} -> {:error, operation_error("color profile", reason)}
    end
  end

  defp with_profile_of(image, {:ok, result}) do
    with {:ok, profile} <- color_converted(Image.ICCProfile.embedded(image), "color profile") do
      color_converted(Image.ICCProfile.put(result, profile), "color profile")
    end
  end

  defp with_profile_of(_image, error) do
    error
  end

  # `largest?` sizes the image as large as `:max_pixels` and the output
  # format's longest side allow, and no larger than it is without
  # `upscale?`. Rounding down keeps the area within the limit.
  defp largest_size(%Operations.Resize{largest?: true} = resize, image, options) do
    width = Image.width(image)
    height = Image.height(image)
    scale = largest_scale(resize, {width, height}, options)

    {:ok,
     %{
       resize
       | largest?: false,
         width: max(floor(width * scale), 1),
         height: max(floor(height * scale), 1),
         fit: :squeeze
     }}
  end

  defp largest_size(operation, _image, _options) do
    {:ok, operation}
  end

  defp largest_scale(%Operations.Resize{upscale?: upscale?}, {width, height}, options) do
    by_area = area_scale(Keyword.get(options, :max_pixels), width * height)

    by_side =
      side_scale(Encoder.max_side(Keyword.get(options, :output_format)), max(width, height))

    scale = min(by_area, by_side)

    if upscale? do
      scale
    else
      min(scale, 1.0)
    end
  end

  defp area_scale(nil, _area) do
    1.0
  end

  defp area_scale(max_pixels, area) do
    :math.sqrt(max_pixels / area)
  end

  defp side_scale(:infinity, _longest) do
    1.0e300
  end

  defp side_scale(max_side, longest) do
    max_side / longest
  end

  # A Resize with `upscale?: false` (IIIF sizes without `^`) never
  # makes the image larger than its input. A fit-within box (`:contain`
  # with both a width and a height, IIIF `!w,h`) scales down to fit
  # instead, so it becomes `:scale_down`. Any other size that would
  # come out larger than the input in either dimension is refused, as
  # the IIIF Image API requires. Operations other than Resize pass through.
  defp upscale_policy(%Operations.Resize{upscale?: false} = resize, image) do
    if fit_within?(resize) do
      {:ok, %{resize | fit: :scale_down}}
    else
      refuse_upscale(resize, image)
    end
  end

  defp upscale_policy(operation, _image) do
    {:ok, operation}
  end

  defp fit_within?(%Operations.Resize{fit: :contain, size_pct: nil, width: width, height: height}) do
    not is_nil(width) and not is_nil(height) and width != :auto
  end

  defp fit_within?(_resize) do
    false
  end

  defp refuse_upscale(resize, image) do
    source = {Image.width(image), Image.height(image)}

    case projected_dimensions(resize, image) do
      {width, height} = output when width > elem(source, 0) or height > elem(source, 1) ->
        {:error,
         Error.new(:invalid_option, "the requested size is larger than the image",
           details: %{size: output, image: source}
         )}

      _unchanged_or_smaller ->
        {:ok, resize}
    end
  end

  # ---------- Resize ----------

  defp apply_operation(%Operations.Resize{} = resize, image, options) do
    resize
    |> jpeg_padding(options)
    |> in_pixels(image)
    |> cap_box(image)
    |> whole_image()
    |> do_resize(image)
  end

  # ---------- Rotate / Flip ----------

  defp apply_operation(%Operations.Rotate{angle: 0}, image, _options) do
    {:ok, image}
  end

  defp apply_operation(%Operations.Rotate{angle: angle, zoom: true}, image, _options) do
    with {:ok, rotated} <- rotate(image, angle, :keep_bands) do
      zoom_to_frame(rotated, Image.width(image), Image.height(image), angle)
    end
  end

  defp apply_operation(%Operations.Rotate{angle: angle} = rotate, image, options) do
    corners = corner_color(rotate, image, Keyword.get(options, :output_format))
    rotate(image, angle, {:corners, corners})
  end

  defp apply_operation(%Operations.Flip{direction: :horizontal}, image, _options) do
    case Image.flip(image, :horizontal) do
      {:ok, _} = success -> success
      {:error, reason} -> {:error, operation_error("flip", reason)}
    end
  end

  defp apply_operation(%Operations.Flip{direction: :vertical}, image, _options) do
    case Image.flip(image, :vertical) do
      {:ok, _} = success -> success
      {:error, reason} -> {:error, operation_error("flip", reason)}
    end
  end

  defp apply_operation(%Operations.Flip{direction: :both}, image, options) do
    with {:ok, flipped} <-
           apply_operation(%Operations.Flip{direction: :horizontal}, image, options) do
      apply_operation(%Operations.Flip{direction: :vertical}, flipped, options)
    end
  end

  # ---------- Trim ----------

  defp apply_operation(
         %Operations.Trim{mode: :border, threshold: t, color: color},
         image,
         _options
       ) do
    case Image.trim(image, trim_options(t, color)) do
      {:ok, _} = success ->
        success

      # A uniform image has nothing to trim: treat that as a no-operation
      # rather than a pipeline failure.
      {:error, %Image.Error{reason: :nothing_to_trim}} ->
        {:ok, image}

      {:error, reason} ->
        {:error, operation_error("trim", reason)}
    end
  end

  defp apply_operation(
         %Operations.Trim{mode: :explicit, top: top, right: right, bottom: bottom, left: left},
         image,
         _options
       ) do
    width = Image.width(image)
    height = Image.height(image)
    crop_w = width - left - right
    crop_h = height - top - bottom

    if crop_w < 1 or crop_h < 1 do
      {:error,
       Error.new(:invalid_option, "the trim removes the whole image",
         details: %{image: {width, height}, top: top, right: right, bottom: bottom, left: left}
       )}
    else
      case Image.crop(image, left, top, crop_w, crop_h) do
        {:ok, _} = success -> success
        {:error, reason} -> {:error, operation_error("trim", reason)}
      end
    end
  end

  # ---------- Crop ----------

  # A region is cut short where it runs past an edge. One that starts
  # outside the image, or that is less than a pixel wide or high once
  # resolved, is refused, as the IIIF Image API asks.
  defp apply_operation(
         %Operations.Crop{units: :pixels, x: x, y: y, width: w, height: h},
         image,
         _options
       ) do
    do_crop(image, trunc(x), trunc(y), trunc(w), trunc(h))
  end

  # Percentage coordinates resolve against the actual source
  # dimensions at apply time. Same operation can therefore be reused
  # across sources of different sizes — useful for IIIF's
  # `pct:x,y,w,h` region form.
  defp apply_operation(
         %Operations.Crop{units: :percent, x: x, y: y, width: w, height: h},
         image,
         _options
       ) do
    src_w = Image.width(image)
    src_h = Image.height(image)
    px = trunc(src_w * x / 100)
    py = trunc(src_h * y / 100)
    pw = trunc(src_w * w / 100)
    ph = trunc(src_h * h / 100)
    do_crop(image, px, py, pw, ph)
  end

  # The largest square, centred in the longer dimension.
  defp apply_operation(%Operations.Crop{units: :square}, image, _options) do
    side = min(Image.width(image), Image.height(image))
    x = div(Image.width(image) - side, 2)
    y = div(Image.height(image) - side, 2)
    do_crop(image, x, y, side, side)
  end

  # ---------- Adjust ----------

  defp apply_operation(%Operations.Adjust{} = adjust, image, _options) do
    do_adjust(adjust, image)
  end

  # ---------- Sharpen / Blur ----------

  defp apply_operation(
         %Operations.Sharpen{method: :unsharp_mask, amount: amount} = sharpen,
         image,
         _options
       )
       when amount != 0 do
    case unsharp_mask_in_light(sharpen, image) do
      {:ok, _} = success -> success
      {:error, reason} -> {:error, operation_error("sharpen", reason)}
    end
  end

  defp apply_operation(
         %Operations.Sharpen{method: :lightness, sigma: sigma} = sharpen,
         image,
         _options
       )
       when sigma > 0 do
    options = [
      sigma: sigma,
      flat_amount: sharpen.flat_amount,
      jagged_amount: sharpen.jagged_amount
    ]

    case Image.sharpen(image, options) do
      {:ok, _} = success -> success
      {:error, reason} -> {:error, operation_error("sharpen", reason)}
    end
  end

  defp apply_operation(%Operations.Sharpen{}, image, _options) do
    {:ok, image}
  end

  defp apply_operation(%Operations.Blur{sigma: sigma} = blur, image, _options) when sigma > 0 do
    case blur_in_light(blur, image) do
      {:ok, _} = success -> success
      {:error, reason} -> {:error, operation_error("blur", reason)}
    end
  end

  defp apply_operation(%Operations.Blur{}, image, _options) do
    {:ok, image}
  end

  # ---------- Background ----------

  defp apply_operation(%Operations.Background{opaque_fill: fill} = background, image, options)
       when is_binary(fill) do
    if Keyword.get(options, :input_alpha?, true) do
      apply_operation(%{background | opaque_fill: nil}, image, options)
    else
      fill_transparent(image, fill)
    end
  end

  defp apply_operation(%Operations.Background{color: color, jpeg: jpeg}, image, options) do
    with {:ok, image} <- background_base(image, color) do
      if jpeg?(options) do
        fill_jpeg(image, color, jpeg)
      else
        fill_behind(image, color, "background")
      end
    end
  end

  # ---------- Colorspace ----------

  # The profile of CMYK would add a megabyte to the response.
  defp apply_operation(%Operations.Colorspace{target: :cmyk}, image, _options) do
    with {:ok, converted} <- color_converted(Image.to_colorspace(image, :cmyk), "colorspace") do
      color_converted(Image.ICCProfile.remove(converted), "colorspace")
    end
  end

  # A colour space given by an ICC profile rather than an interpretation
  # converts by profile and embeds it.
  defp apply_operation(%Operations.Colorspace{target: target}, image, _options)
       when target in @profile_targets do
    color_converted(Image.to_colorspace(image, target, []), "colorspace")
  end

  defp apply_operation(%Operations.Colorspace{target: target}, image, _options) do
    color_converted(Image.to_colorspace(image, target), "colorspace")
  end

  # ---------- IccTransform ----------

  defp apply_operation(
         %Operations.IccTransform{profile: profile, intent: intent},
         image,
         _options
       ) do
    case Image.to_colorspace(image, profile, intent: intent) do
      {:ok, _} = success -> success
      {:error, reason} -> {:error, operation_error("icc_transform", reason)}
    end
  end

  # ---------- ReplaceColor ----------

  defp apply_operation(%Operations.ReplaceColor{method: :shift} = replace, image, _options) do
    with {:ok, image} <- color_converted(ColorProfile.prepare(image, :srgb), "replace_color"),
         {:ok, image} <- in_color_for_replacement(image, replace) do
      shift_color(replace, image)
    end
  end

  defp apply_operation(%Operations.ReplaceColor{} = replace, image, _options) do
    with {:ok, image} <- in_color_for_replacement(image, replace) do
      case Image.replace_color(image, replace_color_options(replace)) do
        {:ok, replaced} -> without_gain_map(replaced, "replace_color")
        {:error, reason} -> {:error, operation_error("replace_color", reason)}
      end
    end
  end

  # ---------- Border ----------

  defp apply_operation(%Operations.Border{background: nil} = border, image, _options) do
    do_border(border_in_pixels(border, image), image)
  end

  defp apply_operation(%Operations.Border{background: background} = border, image, options) do
    with {:ok, bordered} <- do_border(border_in_pixels(border, image), image) do
      apply_operation(background, bordered, options)
    end
  end

  # ---------- Enhance ----------

  defp apply_operation(%Operations.Enhance{}, image, _options) do
    case Image.enhance(image) do
      {:ok, _} = success -> success
      {:error, reason} -> {:error, operation_error("enhance", reason)}
    end
  end

  # ---------- Equalize ----------

  defp apply_operation(%Operations.Equalize{}, image, _options) do
    case Image.equalize(image, :luminance) do
      {:ok, _} = success -> success
      {:error, reason} -> {:error, operation_error("equalize", reason)}
    end
  end

  # ---------- Vignette ----------

  defp apply_operation(%Operations.Vignette{strength: strength}, image, _options) do
    case fade_to_ellipse(image, strength * 50) do
      {:ok, _} = success -> success
      {:error, reason} -> {:error, operation_error("vignette", reason)}
    end
  end

  # ---------- Sepia ----------

  defp apply_operation(%Operations.Sepia{strength: strength, method: method}, image, _options)
       when strength == 0 and method != :threshold do
    {:ok, image}
  end

  defp apply_operation(%Operations.Sepia{method: :display_p3} = sepia, image, _options) do
    do_adjust(%Operations.Adjust{method: :display_p3, sepia: sepia}, image)
  end

  defp apply_operation(%Operations.Sepia{} = sepia, image, _options) do
    case do_sepia(sepia, image) do
      {:ok, _} = success -> success
      {:error, reason} -> {:error, operation_error("sepia", reason)}
    end
  end

  # ---------- Tint ----------

  defp apply_operation(%Operations.Tint{method: :display_p3} = tint, image, _options) do
    do_adjust(%Operations.Adjust{method: :display_p3, tint: tint}, image)
  end

  defp apply_operation(%Operations.Tint{color: color}, image, _options) do
    case Image.tint(image, color) do
      {:ok, _} = success -> success
      {:error, reason} -> {:error, operation_error("tint", reason)}
    end
  end

  # ---------- Opacity ----------

  defp apply_operation(%Operations.Opacity{factor: 1.0}, image, _options) do
    {:ok, image}
  end

  defp apply_operation(%Operations.Opacity{factor: factor}, image, _options) do
    case Image.multiply_alpha(image, factor) do
      {:ok, translucent} -> without_gain_map(translucent, "opacity")
      {:error, reason} -> {:error, operation_error("opacity", reason)}
    end
  end

  # ---------- Pixelate ----------

  defp apply_operation(%Operations.Pixelate{method: :center, scale: scale}, image, _options)
       when is_number(scale) do
    case center_blocks(image, 1 / scale) do
      {:ok, _} = success -> success
      {:error, reason} -> {:error, operation_error("pixelate", reason)}
    end
  end

  defp apply_operation(%Operations.Pixelate{scale: scale}, image, _options) do
    scale = Operations.Pixelate.scale_for(scale, Image.width(image), Image.height(image))

    case Image.pixelate(image, scale) do
      {:ok, _} = success -> success
      {:error, reason} -> {:error, operation_error("pixelate", reason)}
    end
  end

  # ---------- PixelateFaces ----------
  #
  # Falls back to no-operation when `:image_vision` isn't loaded —
  # users get a normal image (rather than an error) so the
  # request still succeeds. Document as ⚠️ in the conformance
  # guides.
  defp apply_operation(%Operations.PixelateFaces{scale: scale}, image, _options)
       when is_number(scale) and scale >= 1.0 do
    {:ok, image}
  end

  defp apply_operation(%Operations.PixelateFaces{scale: scale}, image, _options) do
    case Image.Plug.FaceAware.pixelate_faces(image, scale) do
      {:ok, _} = success -> success
      {:error, :unavailable} -> {:ok, image}
      {:error, reason} -> {:error, operation_error("pixelate_faces", reason)}
    end
  end

  # ---------- Cartoonify ----------

  defp apply_operation(%Operations.Cartoonify{} = cartoon, image, _options) do
    options = [line_strength: cartoon.line_strength, color_reduction: cartoon.color_reduction]

    case Image.cartoonify(image, options) do
      {:ok, _} = success -> success
      {:error, reason} -> {:error, operation_error("cartoonify", reason)}
    end
  end

  # ---------- Posterize ----------

  defp apply_operation(%Operations.Posterize{levels: levels}, image, _options) do
    case Image.posterize(image, levels) do
      {:ok, _} = success -> success
      {:error, reason} -> {:error, operation_error("posterize", reason)}
    end
  end

  # ---------- Threshold ----------

  defp apply_operation(%Operations.Threshold{level: level}, image, _options) do
    case Image.threshold(image, level) do
      {:ok, _} = success -> success
      {:error, reason} -> {:error, operation_error("threshold", reason)}
    end
  end

  # ---------- Rounded ----------

  defp apply_operation(%Operations.Rounded{} = rounded, image, _options) do
    with {:ok, image} <- cut_to_request(rounded, image),
         {:ok, image} <- cut_to_square(rounded, image) do
      case round_corners(rounded, image) do
        {:ok, _} = success -> success
        {:error, reason} -> {:error, operation_error("rounded", reason)}
      end
    end
  end

  # ---------- DropShadow ----------

  defp apply_operation(%Operations.DropShadow{} = shadow, image, _options) do
    case Image.drop_shadow(image,
           color: shadow.color,
           opacity: shadow.opacity,
           sigma: shadow.sigma,
           dx: shadow.dx,
           dy: shadow.dy
         ) do
      {:ok, _} = success -> success
      {:error, reason} -> {:error, operation_error("drop_shadow", reason)}
    end
  end

  # ---------- Fade ----------

  defp apply_operation(%Operations.Fade{edges: edges, length: length}, image, _options) do
    case Image.fade(image, edges: edges, length: length) do
      {:ok, faded} -> without_gain_map(faded, "fade")
      {:error, reason} -> {:error, operation_error("fade", reason)}
    end
  end

  # ---------- Segment (placeholder) ----------

  defp apply_operation(%Operations.Segment{}, image, _options) do
    # Subject segmentation lands in a later milestone. Carry the
    # image through unchanged.
    {:ok, image}
  end

  # ---------- Draw (overlays / watermarks) ----------

  defp apply_operation(%Operations.Draw{layers: []}, _image, _options) do
    {:error, Error.new(:not_implemented, "draw operation has no layers")}
  end

  # `split_layers/1` has made each layer an operation of its own.
  defp apply_operation(%Operations.Draw{layers: [layer]}, image, options) do
    case Keyword.fetch(options, :resolve_layer_source) do
      {:ok, resolver} when is_function(resolver, 1) ->
        render_layer(image, layer, resolver, options)

      _ ->
        {:error,
         Error.new(
           :invalid_option,
           "interpreter cannot run a Draw operation without a :resolve_layer_source function"
         )}
    end
  end

  defp apply_operation(%Operations.Stage{}, image, _options) do
    {:ok, image}
  end

  defp apply_operation(operation, _image, _options) do
    {:error,
     Error.new(:not_implemented, "interpreter does not yet handle this operation kind",
       details: %{operation: inspect(operation.__struct__)}
     )}
  end

  defp operation_error(name, reason) do
    Error.new(:pipeline_failed, "#{name} failed", details: %{reason: format_reason(reason)})
  end

  # ---------- Crop helpers ----------

  # Clamp to the source bounds so out-of-range regions (which
  # IIIF's spec permits the server to silently truncate) don't
  # crash libvips.
  defp do_crop(image, x, y, w, h) do
    src_w = Image.width(image)
    src_h = Image.height(image)

    if region_outside?({x, y, w, h}, src_w, src_h) do
      {:error,
       Error.new(:invalid_option, "the region is outside the image or has no pixels",
         details: %{region: {x, y, w, h}, image: {src_w, src_h}}
       )}
    else
      cut(image, x, y, min(w, src_w - x), min(h, src_h - y))
    end
  end

  defp region_outside?({x, y, width, height}, image_width, image_height) do
    x < 0 or y < 0 or x >= image_width or y >= image_height or width < 1 or height < 1
  end

  defp cut(image, x, y, width, height) do
    case Image.crop(image, x, y, width, height) do
      {:ok, _} = success -> success
      {:error, reason} -> {:error, operation_error("crop", reason)}
    end
  end

  # ---------- Adjust helpers ----------

  defp unsharp_mask_in_light(%Operations.Sharpen{light: :encoded} = sharpen, image) do
    Image.unsharp_mask(image, unsharp_mask_options(sharpen))
  end

  defp unsharp_mask_in_light(%Operations.Sharpen{light: :linear} = sharpen, image) do
    Image.with_colorspace(image, :scrgb, &Image.unsharp_mask(&1, unsharp_mask_options(sharpen)))
  end

  defp unsharp_mask_options(%Operations.Sharpen{radius: nil} = sharpen) do
    sharpen
    |> Map.take([:average, :amount, :threshold, :alpha])
    |> Map.merge(average_options(sharpen))
    |> Map.to_list()
  end

  defp unsharp_mask_options(%Operations.Sharpen{radius: radius} = sharpen) do
    [{:radius, radius} | unsharp_mask_options(%{sharpen | radius: nil})]
  end

  # A box has no sigma, and the field's default of `0.0` is not a valid one.
  defp average_options(%Operations.Sharpen{average: :box}) do
    %{}
  end

  defp average_options(%Operations.Sharpen{average: :gaussian, sigma: sigma}) do
    %{sigma: sigma}
  end

  defp blur_in_light(%Operations.Blur{light: :encoded} = blur, image) do
    blur_to_edges(blur, image)
  end

  defp blur_in_light(%Operations.Blur{light: :linear} = blur, image) do
    Image.with_colorspace(image, :scrgb, fn linear -> blur_to_edges(blur, linear) end)
  end

  defp blur_to_edges(%Operations.Blur{edges: :copy} = blur, image) do
    Image.blur(image, blur_options(blur))
  end

  # `Image.blur/2` repeats the edge pixels, so the image is reflected past
  # its edges by the reach of the mask, blurred and cut back.
  defp blur_to_edges(%Operations.Blur{edges: :mirror} = blur, image) do
    width = Image.width(image)
    height = Image.height(image)
    margin = ceil(4 * blur.sigma)

    with {:ok, reflected} <-
           Image.embed(image, width + 2 * margin, height + 2 * margin,
             x: margin,
             y: margin,
             extend_mode: :mirror
           ),
         {:ok, blurred} <- Image.blur(reflected, blur_options(blur)) do
      Image.crop(blurred, margin, margin, width, height)
    end
  end

  defp blur_options(%Operations.Blur{mask: :short, sigma: sigma}) do
    [sigma: sigma]
  end

  defp blur_options(%Operations.Blur{mask: :full, sigma: sigma}) do
    [sigma: sigma, min_amplitude: 0.01, precision: :float]
  end

  defp do_sepia(%Operations.Sepia{method: :threshold, strength: strength}, image) do
    SepiaTone.apply(image, strength)
  end

  defp do_sepia(%Operations.Sepia{strength: strength}, image) do
    Image.sepia(image, strength)
  end

  defp do_adjust(%Operations.Adjust{method: :encoded} = adjust, image) do
    image
    |> EncodedAdjust.apply(adjust)
    |> adjusted()
  end

  defp do_adjust(%Operations.Adjust{method: :display_p3} = adjust, image) do
    image
    |> DisplayP3Adjust.apply(adjust)
    |> adjusted()
  end

  defp do_adjust(%Operations.Adjust{method: :hsl} = adjust, image) do
    image
    |> HslAdjust.apply(adjust)
    |> adjusted()
  end

  # A grey has no use for the profile of the colours, and Cloudinary drops it.
  defp do_adjust(%Operations.Adjust{method: :luma} = adjust, image) do
    with {:ok, adjusted} <- adjusted(HslAdjust.apply(image, adjust)) do
      if adjust.saturation == 0.0 do
        adjusted(ColorProfile.assume_srgb(adjusted))
      else
        {:ok, adjusted}
      end
    end
  end

  defp do_adjust(adjust, image) do
    image
    |> apply_brightness(adjust.brightness)
    |> apply_then(&apply_contrast(&1, adjust.contrast))
    |> apply_then(&apply_saturation(&1, adjust.saturation))
    |> apply_then(&apply_gamma(&1, adjust.gamma))
  end

  defp adjusted({:ok, _image} = success) do
    success
  end

  defp adjusted({:error, reason}) do
    {:error, operation_error("adjust", reason)}
  end

  defp apply_then({:ok, image}, fun) do
    fun.(image)
  end

  defp apply_then({:error, _} = error, _fun) do
    error
  end

  defp apply_brightness(image, multiplier) when multiplier == 1.0 do
    {:ok, image}
  end

  defp apply_brightness(image, multiplier) do
    case Image.brightness(image, multiplier) do
      {:ok, _} = success -> success
      {:error, reason} -> {:error, operation_error("brightness", reason)}
    end
  end

  defp apply_contrast(image, multiplier) when multiplier == 1.0 do
    {:ok, image}
  end

  defp apply_contrast(image, multiplier) do
    case Image.contrast(image, multiplier) do
      {:ok, _} = success -> success
      {:error, reason} -> {:error, operation_error("contrast", reason)}
    end
  end

  defp apply_saturation(image, multiplier) when multiplier == 1.0 do
    {:ok, image}
  end

  defp apply_saturation(image, multiplier) do
    case Image.saturation(image, multiplier) do
      {:ok, _} = success -> success
      {:error, reason} -> {:error, operation_error("saturation", reason)}
    end
  end

  defp apply_gamma(image, multiplier) when multiplier == 1.0 do
    {:ok, image}
  end

  defp apply_gamma(image, multiplier) do
    case Image.gamma(image, multiplier) do
      {:ok, _} = success -> success
      {:error, reason} -> {:error, operation_error("gamma", reason)}
    end
  end

  # ---------- Rounded helpers ----------

  defp cut_to_request(%Operations.Rounded{cut: %{border: border, sides: sides}}, image)
       when border > 0 do
    {width, height, _bands} = Image.shape(image)
    {cut_width, cut_height} = requested_size(sides, width, height, 2 * border)

    if cut_width == width and cut_height == height do
      {:ok, image}
    else
      Image.crop(image, 0, 0, max(cut_width, 1), max(cut_height, 1))
    end
  end

  defp cut_to_request(_rounded, image) do
    {:ok, image}
  end

  # The other side is divided by the ratio of the sizes in floating point
  # and rounded down, as ImageKit does, so 310 / (310 / 300) is 299
  # (measured on the live CDN, 2026-12-13).
  defp requested_size(:width, width, height, borders) do
    {width - borders, trunc(height / (width / (width - borders)))}
  end

  defp requested_size(:height, width, height, borders) do
    {trunc(width / (height / (height - borders))), height - borders}
  end

  defp requested_size(:both, width, height, borders) do
    {width - borders, height - borders}
  end

  defp cut_to_square(%Operations.Rounded{circle: true, radius: radius}, image) do
    {width, height, _bands} = Image.shape(image)
    side = min(width, height)

    # `:max` is more than any number. ImageKit centres the square rounding
    # down (measured on the live CDN, 2026-12-13).
    if radius > max(width, height) / 2 do
      Image.crop(image, div(width - side, 2), div(height - side, 2), side, side)
    else
      {:ok, image}
    end
  end

  defp cut_to_square(_rounded, image) do
    {:ok, image}
  end

  # ImageKit's corners are elliptical when the radius is more than half the
  # shorter side: each radius is reduced to half its own side, and the arcs
  # fit the radius as given (measured on the live CDN, 2026-12-13).
  # Cloudinary's stay round, with the half pixel of `cut_corners/2`.
  defp round_corners(%Operations.Rounded{circle: true, radius: radius}, image)
       when is_integer(radius) do
    with {:ok, image} <- ensure_layer_alpha(image),
         {:ok, shape} <-
           rounded_rectangle(
             Image.width(image),
             Image.height(image),
             {radius, radius}
           ) do
      Image.compose(image, shape, blend_mode: :dest_in)
    end
  end

  defp round_corners(%Operations.Rounded{radius: radius}, image) do
    cut_corners(image, radius)
  end

  # ---------- Draw helpers ----------

  # A layer is skipped on a base smaller than its `:min_base`. Otherwise
  # its lengths are resolved against the base, its own operations are run, and it
  # is sized (the main image's fit and gravity rules, with `:pad` padding
  # transparently), rotated, backed by its `:background`, faded by its `:opacity`, tiled
  # by its `:repeat`, and composited at its position.
  defp render_layer(
         base,
         %Operations.Draw.Layer{min_base: {min_width, min_height}} = layer,
         resolver,
         options
       ) do
    if Image.width(base) < min_width or Image.height(base) < min_height do
      {:ok, base}
    else
      draw_layer(base, resolve_lengths(layer, base), resolver, options)
    end
  end

  defp draw_layer(base, layer, resolver, options) do
    with {:ok, overlay} <- resolve_layer(resolver, layer.source),
         {:ok, overlay} <- prepare_profile(overlay, Keyword.fetch!(options, :color_profile)),
         {:ok, overlay} <- run_layer_operations(overlay, layer.operations, options),
         {:ok, shaped} <- shape_layer(overlay, layer, options),
         {:ok, tiled, position} <- tile_layer(base, shaped, layer),
         {:ok, composed} <- compose_layer(base, tiled, position) do
      keep_base_bands(composed, base)
    end
  end

  defp shape_layer(overlay, layer, options) do
    max_pixels = Keyword.get(options, :max_pixels)

    with :ok <- check_projected(layer_dimensions(overlay, layer), max_pixels, layer),
         {:ok, sized} <- size_layer(overlay, layer),
         {:ok, rotated} <- maybe_rotate_layer(sized, layer.rotate),
         {:ok, backed} <- in_values(rotated, &maybe_layer_background(&1, layer.background)) do
      maybe_layer_opacity(backed, layer.opacity)
    end
  end

  # The format of the response says nothing of a layer, whose corners stay
  # transparent whatever it is. The chain of a layer with operations ends here, so
  # that only the base's is behind the composed image.
  defp run_layer_operations(overlay, [], _options) do
    {:ok, overlay}
  end

  defp run_layer_operations(overlay, operations, options) do
    mode = Keyword.fetch!(options, :color_profile)
    pipeline = %Pipeline{operations: operations, output: %Operations.Format{color_profile: mode}}

    with {:ok, transformed} <- execute(pipeline, overlay, Keyword.delete(options, :output_format)) do
      Chain.restart(transformed, Keyword.take(options, [:max_pixels]))
    end
  end

  # The resolver may return an `Image.Plug.Error` or a library error.
  defp resolve_layer(resolver, source) do
    case resolver.(source) do
      {:ok, overlay} -> open_layer(overlay)
      {:error, %Error{}} = error -> error
      {:error, reason} -> {:error, operation_error("draw", reason)}
    end
  end

  defp open_layer(overlay) do
    with :ok <- SourceFormat.ensure_readable(overlay) do
      orient_upright(overlay, nil)
    end
  end

  # Only the part of the overlay on the base is composited:
  # `Image.compose/3` does not place an overlay at a negative offset.
  defp compose_layer(base, overlay, {x, y}) do
    case visible_part(base, overlay, x, y) do
      {:ok, visible, position} -> compose_visible(base, visible, position)
      :outside -> {:ok, base}
      {:error, _} = error -> error
    end
  end

  defp compose_visible(base, overlay, {x, y}) do
    case Image.compose(base, overlay, x: x, y: y) do
      {:ok, _composed} = success -> success
      {:error, reason} -> {:error, operation_error("draw", reason)}
    end
  end

  defp visible_part(base, overlay, x, y) when x >= 0 and y >= 0 do
    if x < Image.width(base) and y < Image.height(base) do
      {:ok, overlay, {x, y}}
    else
      :outside
    end
  end

  defp visible_part(base, overlay, x, y) do
    left = max(-x, 0)
    top = max(-y, 0)
    width = min(Image.width(overlay) - left, Image.width(base) - max(x, 0))
    height = min(Image.height(overlay) - top, Image.height(base) - max(y, 0))

    if width > 0 and height > 0 do
      crop_visible(overlay, {left, top, width, height}, {max(x, 0), max(y, 0)})
    else
      :outside
    end
  end

  defp crop_visible(overlay, {left, top, width, height}, position) do
    case Image.crop(overlay, left, top, width, height) do
      {:ok, visible} -> {:ok, visible, position}
      {:error, reason} -> {:error, operation_error("draw", reason)}
    end
  end

  # A layer's fractional sizes, offsets and margin in pixels of the base.
  defp resolve_lengths(%Operations.Draw.Layer{} = layer, base) do
    base_width = Image.width(base)
    base_height = Image.height(base)
    {margin_x, margin_y} = layer_margin(layer, base)

    %{
      layer
      | width: size_in_pixels(layer.width, base_width, margin_x),
        height: size_in_pixels(layer.height, base_height, margin_y),
        position: position_in_pixels(layer.position, base_width, base_height)
    }
  end

  defp layer_margin(%Operations.Draw.Layer{margin: margin}, base) do
    {length_in_pixels(margin, Image.width(base)), length_in_pixels(margin, Image.height(base))}
  end

  defp size_in_pixels({:fraction, fraction, margins}, dimension, margin) do
    max(round(fraction * (dimension - margins * margin)), 1)
  end

  defp size_in_pixels(size, _dimension, _margin) do
    size
  end

  defp position_in_pixels({:offset, sides}, base_width, base_height) do
    {:offset,
     Enum.map(sides, fn
       {side, length} when side in [:left, :right] -> {side, length_in_pixels(length, base_width)}
       {side, length} -> {side, length_in_pixels(length, base_height)}
     end)}
  end

  defp position_in_pixels(position, _base_width, _base_height) do
    position
  end

  defp length_in_pixels({:fraction, fraction}, dimension) do
    round(fraction * dimension)
  end

  defp length_in_pixels(pixels, _dimension) do
    pixels
  end

  # A padded layer is fitted inside the box it is padded to, so `:pad` and
  # `:pad_scale_down` project to the size of the box.
  defp layer_dimensions(overlay, %Operations.Draw.Layer{fit: fit} = layer) do
    layer
    |> layer_resize(fit)
    |> projected_dimensions(overlay)
  end

  defp size_layer(overlay, %Operations.Draw.Layer{width: nil, height: nil}) do
    {:ok, overlay}
  end

  defp size_layer(overlay, %Operations.Draw.Layer{fit: fit} = layer)
       when fit in [:pad, :pad_scale_down] do
    resize = layer_resize(layer, layer_pad_fit(fit))
    {target_width, target_height} = resolve_dimensions(resize, overlay)

    with {:ok, sized} <- do_resize(resize, overlay),
         {:ok, with_alpha} <- ensure_layer_alpha(sized) do
      case Image.embed(with_alpha, target_width, target_height) do
        {:ok, _} = success -> success
        {:error, reason} -> {:error, operation_error("draw layer pad", reason)}
      end
    end
  end

  defp size_layer(overlay, %Operations.Draw.Layer{fit: fit} = layer) do
    do_resize(layer_resize(layer, fit), overlay)
  end

  # A padded layer is fitted inside its box first: enlarged or not.
  defp layer_pad_fit(:pad) do
    :contain
  end

  defp layer_pad_fit(:pad_scale_down) do
    :scale_down
  end

  # The layer's box, fit and gravity as a `Resize`, so a layer is sized by
  # the same rules as the main image.
  defp layer_resize(%Operations.Draw.Layer{width: width, height: height, gravity: gravity}, fit) do
    %Operations.Resize{width: width, height: height, fit: fit, gravity: gravity}
  end

  defp ensure_layer_alpha(image) do
    if Image.has_alpha?(image) do
      {:ok, image}
    else
      case Image.add_alpha(image, :opaque) do
        {:ok, _} = success -> success
        {:error, reason} -> {:error, operation_error("draw layer alpha", reason)}
      end
    end
  end

  # `:background` fills the layer's transparent pixels, padding included.
  defp maybe_layer_background(image, nil) do
    {:ok, image}
  end

  defp maybe_layer_background(image, color) do
    fill_behind(image, color, "draw layer background")
  end

  defp maybe_layer_opacity(image, opacity) when opacity == 1.0 do
    {:ok, image}
  end

  defp maybe_layer_opacity(image, opacity) do
    case Image.multiply_alpha(image, opacity) do
      {:ok, _} = success -> success
      {:error, reason} -> {:error, operation_error("draw layer opacity", reason)}
    end
  end

  # `repeat: true` tiles the layer over the whole base from its top-left
  # corner; `:x` tiles a row across the base at the layer's vertical
  # position and `:y` a column at its horizontal position. The tiles are
  # cropped to the base.
  defp tile_layer(base, overlay, %Operations.Draw.Layer{repeat: false} = layer) do
    {:ok, overlay, layer_position(base, overlay, layer.position, layer.anchor)}
  end

  defp tile_layer(base, overlay, %Operations.Draw.Layer{repeat: true}) do
    with {:ok, tiled} <- replicate_layer(overlay, Image.width(base), Image.height(base)) do
      {:ok, tiled, {0, 0}}
    end
  end

  defp tile_layer(base, overlay, %Operations.Draw.Layer{repeat: :x} = layer) do
    {_x, y} = layer_position(base, overlay, layer.position, layer.anchor)

    with {:ok, tiled} <- replicate_layer(overlay, Image.width(base), Image.height(overlay)) do
      {:ok, tiled, {0, y}}
    end
  end

  defp tile_layer(base, overlay, %Operations.Draw.Layer{repeat: :y} = layer) do
    {x, _y} = layer_position(base, overlay, layer.position, layer.anchor)

    with {:ok, tiled} <- replicate_layer(overlay, Image.width(overlay), Image.height(base)) do
      {:ok, tiled, {x, 0}}
    end
  end

  # imgix's `mark-tile=grid`, as measured on the live CDN: tiles `margin`
  # apart, columns starting `margin` left of the base, rows ending flush
  # with its bottom, all clipped to the base less `margin` at its right
  # and top. Each cell is the tile with the margin to its right and
  # below it.
  defp tile_layer(base, overlay, %Operations.Draw.Layer{repeat: :grid} = layer) do
    {margin_x, margin_y} = layer_margin(layer, base)
    region_width = Image.width(base) - margin_x
    region_height = Image.height(base) - margin_y
    cell_width = Image.width(overlay) + margin_x
    cell_height = Image.height(overlay) + margin_y

    if region_width > 0 and region_height > 0 do
      across = ceil_div(margin_x + region_width, cell_width)
      down = ceil_div(max(region_height - Image.height(overlay), 0), cell_height) + 1
      top = (down - 1) * cell_height - (region_height - Image.height(overlay))

      with {:ok, cell} <- grid_cell(overlay, cell_width, cell_height),
           {:ok, grid} <- replicate_cells(cell, across, down),
           {:ok, region} <- crop_grid(grid, {margin_x, top, region_width, region_height}) do
        {:ok, region, {0, margin_y}}
      end
    else
      {:ok, overlay, {Image.width(base), Image.height(base)}}
    end
  end

  defp grid_cell(overlay, cell_width, cell_height) do
    with {:ok, with_alpha} <- ensure_layer_alpha(overlay) do
      case Image.embed(with_alpha, cell_width, cell_height, x: 0, y: 0) do
        {:ok, _cell} = success -> success
        {:error, reason} -> {:error, operation_error("draw layer grid", reason)}
      end
    end
  end

  defp replicate_cells(cell, across, down) do
    case Vix.Vips.Operation.replicate(cell, across, down) do
      {:ok, _grid} = success -> success
      {:error, reason} -> {:error, operation_error("draw layer grid", reason)}
    end
  end

  defp crop_grid(grid, {left, top, width, height}) do
    case Image.crop(grid, left, top, width, height) do
      {:ok, _region} = success -> success
      {:error, reason} -> {:error, operation_error("draw layer grid", reason)}
    end
  end

  defp replicate_layer(overlay, width, height) do
    across = ceil_div(width, Image.width(overlay))
    down = ceil_div(height, Image.height(overlay))

    case Vix.Vips.Operation.replicate(overlay, across, down) do
      {:ok, tiled} -> crop_tiles(tiled, width, height)
      {:error, reason} -> {:error, operation_error("draw layer repeat", reason)}
    end
  end

  defp crop_tiles(tiled, width, height) do
    case Image.crop(tiled, 0, 0, width, height) do
      {:ok, _} = success -> success
      {:error, reason} -> {:error, operation_error("draw layer repeat", reason)}
    end
  end

  defp ceil_div(numerator, denominator) do
    div(numerator + denominator - 1, denominator)
  end

  # Compositing a layer with an alpha band onto an opaque base yields an
  # alpha band that is opaque everywhere; dropping it keeps the base's
  # bands, as every other operation does.
  defp keep_base_bands(composed, base) do
    if Image.has_alpha?(base) or not Image.has_alpha?(composed) do
      {:ok, composed}
    else
      {without_alpha, _alpha} = Image.split_alpha(composed)
      {:ok, without_alpha}
    end
  end

  defp maybe_rotate_layer(image, angle) when angle == 0 do
    {:ok, image}
  end

  defp maybe_rotate_layer(image, angle) do
    rotate(image, angle, {:corners, :transparent})
  end

  # Where a centred layer starts. Half a pixel rounds down, as on imgix.
  defp centred_start(base, layer) do
    max(div(base - layer, 2), 0)
  end

  defp layer_position(base, overlay, nil, _anchor) do
    {centred_start(Image.width(base), Image.width(overlay)),
     centred_start(Image.height(base), Image.height(overlay))}
  end

  defp layer_position(base, overlay, {:inside, across, down}, _anchor) do
    {inside_position(across, Image.width(base), Image.width(overlay)),
     inside_position(down, Image.height(base), Image.height(overlay))}
  end

  defp layer_position(base, overlay, {:offset, sides}, {anchor_x, anchor_y}) do
    base_w = Image.width(base)
    base_h = Image.height(base)
    overlay_w = Image.width(overlay)
    overlay_h = Image.height(overlay)

    x =
      cond do
        is_integer(sides[:left]) -> sides[:left] - round(anchor_x * overlay_w)
        is_integer(sides[:right]) -> max(base_w - overlay_w - sides[:right], 0)
        true -> centred_start(base_w, overlay_w)
      end

    y =
      cond do
        is_integer(sides[:top]) -> sides[:top] - round(anchor_y * overlay_h)
        is_integer(sides[:bottom]) -> max(base_h - overlay_h - sides[:bottom], 0)
        true -> centred_start(base_h, overlay_h)
      end

    {x, y}
  end

  # As ImageKit places a layer, measured on the live CDN: the point of the
  # base is cut off to a whole pixel and the layer's rounded.
  defp inside_position(:center, base_size, size) do
    clamp_offset(round((base_size - size) / 2), base_size - size)
  end

  defp inside_position({base_point, layer_point, pixels}, base_size, size) do
    position = trunc(base_point * base_size) + pixels - layer_point * size
    clamp_offset(floor(position + 0.5), base_size - size)
  end

  # ---------- ReplaceColor helpers ----------

  defp shift_color(%Operations.ReplaceColor{from: :auto} = replace, image) do
    case ProminentColor.pick(image) do
      {:ok, lab} -> shift_color(replace, lab, image)
      :none -> {:ok, image}
      {:error, reason} -> {:error, operation_error("replace_color", reason)}
    end
  end

  defp shift_color(%Operations.ReplaceColor{from: from} = replace, image) do
    case Color.convert(from, Color.Lab) do
      {:ok, %Color.Lab{l: l, a: a, b: b}} -> shift_color(replace, [l, a, b], image)
      {:error, reason} -> {:error, operation_error("replace_color", reason)}
    end
  end

  defp shift_color(%Operations.ReplaceColor{} = replace, [l, a, b], image) do
    options = [
      color: %Color.Lab{l: l, a: a, b: b},
      replace_with: replace.to,
      threshold: shift_threshold(replace.threshold, :math.sqrt(a * a + b * b))
    ]

    case Image.shift_color(image, options) do
      {:ok, _} = success -> success
      {:error, reason} -> {:error, operation_error("replace_color", reason)}
    end
  end

  defp shift_threshold(tolerance, _chroma) when tolerance <= 0 do
    0
  end

  defp shift_threshold(tolerance, chroma) do
    :math.sqrt(tolerance * chroma)
    |> max(@least_threshold)
    |> min(@most_threshold)
  end

  defp replace_color_options(%Operations.ReplaceColor{
         to: to,
         from: from,
         threshold: threshold,
         less_than: less_than,
         greater_than: greater_than,
         blend?: blend?
       }) do
    base = [replace_with: to, blend: blend?]

    if not is_nil(less_than) and not is_nil(greater_than) do
      [{:less_than, less_than}, {:greater_than, greater_than} | base]
    else
      [{:color, from}, {:threshold, threshold} | base]
    end
  end

  # A greyscale image stays one only when every colour involved is grey:
  # `Image.replace_color/2` writes the replacement, and reads the colour to
  # look for, as greys in a greyscale image.
  defp in_color_for_replacement(image, %Operations.ReplaceColor{} = replace) do
    colors =
      [replace.to, replace.from, replace.less_than, replace.greater_than]
      |> Enum.reject(&(&1 in [nil, :auto]))

    colored = Enum.find(colors, List.first(colors), &(not grey?(&1)))
    in_color(image, colored)
  end

  # The gain map of an UltraHDR image says how much brighter each part of the
  # picture is on an HDR screen. Where a plain colour takes the place of the
  # picture, or shows through it, that colour would glow, so the map goes.
  defp without_gain_map(image, operation) do
    case Image.GainMap.remove(image) do
      {:ok, _} = success -> success
      {:error, reason} -> {:error, operation_error(operation, reason)}
    end
  end

  # ---------- Border helpers ----------

  defp do_border(%Operations.Border{placement: :outside, radius: nil} = border, image) do
    width = Image.width(image) + border.left + border.right
    height = Image.height(image) + border.top + border.bottom
    options = [x: border.left, y: border.top, background: border.color]

    with {:ok, base} <- pad_base(image, border.color) do
      case Image.embed(base, width, height, options) do
        {:ok, _} = success -> success
        {:error, reason} -> {:error, operation_error("border", reason)}
      end
    end
  end

  defp do_border(%Operations.Border{placement: :outside} = border, image) do
    with {:ok, base} <- pad_base(image, border.color),
         {:ok, base} <- ensure_layer_alpha(base) do
      case border_around_corners(border, base) do
        {:ok, _} = success -> success
        {:error, reason} -> {:error, operation_error("border", reason)}
      end
    end
  end

  # A width with a fraction of a pixel covers the pixel at its inner edge in
  # proportion: the whole pixels are drawn first, then the image seen through
  # the colour is laid over that edge by how much of each pixel the border
  # covers, blended as light (imgix, measured on the live CDN, 2026-12-13).
  defp do_border(
         %Operations.Border{
           placement: :inside,
           top: top,
           right: right,
           bottom: bottom,
           left: left
         } =
           border,
         image
       )
       when is_float(top) or is_float(right) or is_float(bottom) or is_float(left) do
    whole = %{
      border
      | top: trunc(top),
        right: trunc(right),
        bottom: trunc(bottom),
        left: trunc(left)
    }

    with {:ok, bordered} <- do_border(whole, image),
         {:ok, with_alpha} <- ensure_layer_alpha(bordered),
         {:ok, opacity} <- color_opacity(with_alpha, border.color) do
      case fractional_edge(bordered, border, whole, opacity) do
        {:ok, composed} -> {:ok, alpha_as_in(composed, bordered)}
        {:error, reason} -> {:error, operation_error("border", reason)}
      end
    end
  end

  defp do_border(%Operations.Border{placement: :inside} = border, image) do
    width = Image.width(image) - border.left - border.right
    height = Image.height(image) - border.top - border.bottom

    with {:ok, image} <- in_color(image, border.color),
         {:ok, with_alpha} <- ensure_layer_alpha(image),
         {:ok, opacity} <- color_opacity(with_alpha, border.color) do
      case border_inside(image, opacity, border, {width, height}) do
        {:ok, _} = success -> success
        {:error, reason} -> {:error, operation_error("border", reason)}
      end
    end
  end

  # A width relative to the image is a fraction of its shorter side. Widths
  # that are whole numbers are drawn in whole pixels.
  defp border_in_pixels(%Operations.Border{} = border, image) do
    shorter = min(Image.width(image), Image.height(image))

    sides =
      Enum.map(
        [border.top, border.right, border.bottom, border.left],
        &width_in_pixels(&1, shorter)
      )

    [top, right, bottom, left] = whole_widths(sides)
    %{border | top: top, right: right, bottom: bottom, left: left}
  end

  defp width_in_pixels({:relative, fraction}, shorter) do
    fraction * shorter
  end

  defp width_in_pixels(width, _shorter) do
    width
  end

  defp whole_widths(sides) do
    if Enum.all?(sides, &(&1 == trunc(&1))) do
      Enum.map(sides, &trunc/1)
    else
      sides
    end
  end

  # How much of each pixel the fractional border covers beyond its whole
  # pixels: the share of the pixel outside the border's inner edge, less what
  # the whole pixels already cover.
  defp border_edge(width, height, border, whole) do
    with {:ok, fractional} <- border_coverage(width, height, border),
         {:ok, covered} <- border_coverage(width, height, whole) do
      Vix.Vips.Operation.subtract(fractional, covered)
    end
  end

  # A pixel at a corner takes the larger of the two shares, as imgix draws it.
  defp border_coverage(width, height, border) do
    with {:ok, xy} <- Vix.Vips.Operation.xyz(width, height),
         {:ok, x} <- Vix.Vips.Operation.extract_band(xy, 0),
         {:ok, y} <- Vix.Vips.Operation.extract_band(xy, 1),
         {:ok, across} <- outside_share(x, border.left, width - border.right),
         {:ok, down} <- outside_share(y, border.top, height - border.bottom) do
      Vix.Vips.Operation.bandrank([across, down], index: 1)
    end
  end

  # The share of each pixel along an axis that lies before `start` or after
  # `stop`. `clamp` stops at 0 by default; Vix 0.44.1 raises for an explicit
  # `min: 0.0`.
  defp outside_share(position, start, stop) do
    with {:ok, before} <- Vix.Vips.Operation.linear(position, [-1.0], [start * 1.0]),
         {:ok, before} <- Vix.Vips.Operation.clamp(before, max: 1.0),
         {:ok, beyond} <- Vix.Vips.Operation.linear(position, [1.0], [1.0 - stop]),
         {:ok, beyond} <- Vix.Vips.Operation.clamp(beyond, max: 1.0) do
      Vix.Vips.Operation.add(before, beyond)
    end
  end

  defp fractional_edge(bordered, border, whole, opacity) do
    with {:ok, covered} <- cover(bordered, border.color, opacity),
         {:ok, edge} <- border_edge(Image.width(bordered), Image.height(bordered), border, whole),
         {:ok, layer} <- with_edge_alpha(covered, edge) do
      Image.compose(bordered, layer, linear: true)
    end
  end

  # `Image.compose/3` gives an opaque image an alpha band.
  defp alpha_as_in(composed, image) do
    if Image.has_alpha?(image) do
      composed
    else
      {without_alpha, _alpha} = Image.split_alpha(composed)
      without_alpha
    end
  end

  defp with_edge_alpha(image, edge) do
    if Image.has_alpha?(image) do
      {base, alpha} = Image.split_alpha(image)

      with {:ok, alpha} <- Vix.Vips.Operation.multiply(alpha, edge),
           {:ok, alpha} <- Vix.Vips.Operation.cast(alpha, Vix.Vips.Image.format(image)) do
        Vix.Vips.Operation.bandjoin([base, alpha])
      end
    else
      with {:ok, opaque} <- Image.Pixel.alpha_for(image, 1.0),
           {:ok, alpha} <- Vix.Vips.Operation.linear(edge, [opaque * 1.0], [0.0]),
           {:ok, alpha} <- Vix.Vips.Operation.cast(alpha, Vix.Vips.Image.format(image)) do
        Image.add_alpha(image, alpha)
      end
    end
  end

  # A border around rounded corners is a rounded rectangle in its colour with
  # the shape of the image cut out of it. The two share the edge between them,
  # so their coverage of each pixel adds up.
  defp border_around_corners(border, image) do
    width = Image.width(image) + border.left + border.right
    height = Image.height(image) + border.top + border.bottom
    at = [x: border.left, y: border.top]

    with {:ok, placed} <- Image.embed(image, width, height, [{:background, :transparent} | at]),
         {:ok, color} <- Image.new(placed, color: border.color),
         {:ok, outer} <- cut_border(color, border),
         {:ok, shape} <- Image.new(image, color: :white),
         {:ok, shape} <- cut_corners(shape, border.radius),
         {:ok, ring} <- Image.compose(outer, shape, [{:blend_mode, :dest_out} | at]) do
      Image.compose(placed, ring, x: 0, y: 0, blend_mode: :add)
    end
  end

  defp cut_border(color, %Operations.Border{radius: :max}) do
    cut_corners(color, :max)
  end

  # Cloudinary's outer edge is an arc around the same centre as the inner one,
  # a pixel further out when the width is even.
  defp cut_border(color, %Operations.Border{radius: radius, top: border})
       when rem(border, 2) == 0 do
    {width, height, _bands} = Image.shape(color)

    with {:ok, shape} <- rounded_rectangle(width + 2, height + 2, radius + border + 1),
         {:ok, shape} <- Image.crop(shape, 1, 1, width, height) do
      Image.compose(color, shape, blend_mode: :dest_in)
    end
  end

  defp cut_border(color, %Operations.Border{radius: radius, top: border}) do
    {width, height, _bands} = Image.shape(color)

    with {:ok, shape} <- rounded_rectangle(width, height, radius + border) do
      Image.compose(color, shape, blend_mode: :dest_in)
    end
  end

  defp rounded_rectangle(width, height, radius) do
    with {:ok, white} <- Image.new(width, height, color: :white) do
      Image.rounded(white, radius: radius)
    end
  end

  # Cloudinary's arcs fit a radius half a pixel larger than the one asked for.
  defp cut_corners(image, radius) do
    with {:ok, image} <- ensure_layer_alpha(image),
         {:ok, shape} <- corner_shape(Image.width(image), Image.height(image), radius) do
      Image.compose(image, shape, blend_mode: :dest_in)
    end
  end

  defp corner_shape(width, height, :max) do
    ellipse(width, height)
  end

  defp corner_shape(width, height, radius) do
    rounded_rectangle(width, height, radius + 0.5)
  end

  # A white ellipse that fills `width` x `height`, transparent around it: a
  # circle, squeezed along the shorter side.
  defp ellipse(width, height) do
    side = max(width, height)

    with {:ok, circle} <- rounded_rectangle(side, side, side / 2) do
      Image.resize(circle, width / side, vertical_scale: height / side)
    end
  end

  # Keeps an ellipse inset by a tenth of each side, with its edge blurred.
  # Cloudinary centres it on a pixel, so it is a pixel larger to the right and
  # below.
  defp fade_to_ellipse(image, sigma) do
    {width, height, _bands} = Image.shape(image)
    inset = [x: round(width / 10), y: round(height / 10)]
    inner_width = width - max(2 * inset[:x] - 1, 0)
    inner_height = height - max(2 * inset[:y] - 1, 0)

    with {:ok, ellipse} <- ellipse(inner_width, inner_height),
         {:ok, shape} <- Image.flatten(ellipse, background: :black),
         {:ok, shape} <- Image.embed(shape, width, height, [{:background, :black} | inset]),
         {:ok, shape} <- blur_edge(shape, sigma),
         {:ok, white} <- Image.new(width, height, color: :white),
         {:ok, mask} <- Image.add_alpha(white, shape[0]),
         {:ok, image} <- ensure_layer_alpha(image) do
      Image.compose(image, mask, blend_mode: :dest_in)
    end
  end

  defp blur_edge(shape, sigma) when sigma > 0 do
    Image.blur(shape, sigma: sigma, min_amplitude: 0.01, precision: :float)
  end

  defp blur_edge(shape, _sigma) do
    {:ok, shape}
  end

  # A border that meets itself covers the whole image, and no gain map of an
  # UltraHDR image is left to brighten.
  defp border_inside(image, opacity, border, {width, height}) when width < 1 or height < 1 do
    with {:ok, covered} <- cover(image, border.color, opacity) do
      Image.GainMap.remove(covered)
    end
  end

  # `Image.if_then_else/4` takes the gain map of each side where the mask
  # picks it. The covered side has none, so no light is added under the
  # border, which would glow on an HDR screen.
  defp border_inside(image, opacity, border, {width, height}) do
    {full_width, full_height, _bands} = Image.shape(image)

    with {:ok, covered} <- cover(image, border.color, opacity),
         {:ok, covered} <- Image.GainMap.remove(covered),
         {:ok, inner} <- Image.crop(image, border.left, border.top, width, height),
         {:ok, framed} <-
           Image.embed(inner, full_width, full_height, x: border.left, y: border.top),
         {:ok, outside} <- Image.new(full_width, full_height, bands: 1, color: 0),
         {:ok, interior} <-
           Image.Draw.rect(outside, border.left, border.top, width, height, color: 255) do
      Image.if_then_else(interior, framed, covered)
    end
  end

  # Blocks of exactly `block` pixels from the top left, each the colour
  # sampled between pixels at the centre of its full size, as imgix makes
  # them (measured on the live CDN, 2026-12-13). The edges are copied out
  # far enough that the centre of a block cut short is read from the last
  # pixels of the image.
  defp center_blocks(image, block) do
    width = Image.width(image)
    height = Image.height(image)
    across = ceil(width / block)
    down = ceil(height / block)
    offset = -(block - 1) / 2

    with {:ok, extended} <-
           Vix.Vips.Operation.embed(image, 0, 0, ceil(across * block) + 2, ceil(down * block) + 2,
             extend: :VIPS_EXTEND_COPY
           ),
         {:ok, bilinear} <- Vix.Vips.Interpolate.new("bilinear"),
         {:ok, nearest} <- Vix.Vips.Interpolate.new("nearest"),
         {:ok, samples} <-
           Vix.Vips.Operation.affine(extended, [1 / block, 0.0, 0.0, 1 / block],
             interpolate: bilinear,
             oarea: [0, 0, across, down],
             idx: offset,
             idy: offset
           ) do
      Vix.Vips.Operation.affine(samples, [block * 1.0, 0.0, 0.0, block * 1.0],
        interpolate: nearest,
        extend: :VIPS_EXTEND_COPY,
        oarea: [0, 0, width, height]
      )
    end
  end

  # The image seen through a colour of `opacity`, blended as light.
  defp cover(image, color, opacity) do
    if Image.has_alpha?(image) do
      cover_transparent(image, color)
    else
      Image.with_colorspace(image, :scrgb, fn linear ->
        with {:ok, seen} <- Image.add_alpha(linear, 1.0 - opacity) do
          Image.flatten(seen, background: color)
        end
      end)
    end
  end

  defp cover_transparent(image, color) do
    with {:ok, layer} <- Image.new(image, color: color) do
      Image.compose(image, layer, linear: true)
    end
  end

  # A fit that pads the whole image cuts nothing, so its gravity, which is kept
  # for writing the URL again, must not crop to a face.
  defp whole_image(%Operations.Resize{fit: fit} = resize) when fit in @whole_fits do
    %{resize | gravity: :center}
  end

  defp whole_image(resize) do
    resize
  end

  # A box with a side past `:max_side` is scaled down, both sides by one
  # factor, until that side fits. A fit within it is worked out in the box
  # before it is rounded, and the other fits take the box rounded (imgix,
  # measured on the live CDN, 2026-12-13).
  defp cap_box(
         %Operations.Resize{max_side: max_side, width: width, height: height} = resize,
         image
       )
       when is_integer(max_side) and (not is_nil(width) or not is_nil(height)) do
    source = {Image.width(image), Image.height(image)}
    {box_width, box_height} = exact_box(resize, source)
    largest = max(box_width, box_height)

    if largest > max_side do
      factor = max_side / largest
      capped_box(resize, source, box_width * factor, box_height * factor)
    else
      resize
    end
  end

  defp cap_box(resize, _image) do
    resize
  end

  defp capped_box(%Operations.Resize{fit: fit} = resize, source, box_width, box_height)
       when fit in [:contain, :scale_down] do
    {source_width, source_height} = source
    scale = min(box_width / source_width, box_height / source_height)

    if fit == :scale_down and scale >= 1 do
      %{resize | width: source_width, height: source_height, dpr: 1}
    else
      width = whole_side(source_width * scale)
      height = whole_side(source_height * scale)
      %{resize | width: width, height: height, dpr: 1, fit: :squeeze}
    end
  end

  defp capped_box(resize, _source, box_width, box_height) do
    %{resize | width: whole_side(box_width), height: whole_side(box_height), dpr: 1}
  end

  # A resize with its relative sides and offsets in the pixels of the image.
  defp in_pixels(%Operations.Resize{} = resize, image) do
    width = Image.width(image)
    height = Image.height(image)
    target_width = side_in_pixels(resize.width, width)
    target_height = side_in_pixels(resize.height, height)

    %{
      resize
      | width: ratio_in_pixels(target_width, target_height),
        height: ratio_in_pixels(target_height, target_width),
        gravity: gravity_in_pixels(resize.gravity, width, height),
        x_position: position_in_pixels(resize.x_position, width),
        y_position: position_in_pixels(resize.y_position, height)
    }
  end

  defp position_in_pixels({align, offset}, source) do
    {align, offset_in_pixels(offset, source)}
  end

  defp ratio_in_pixels({:ratio, ratio}, other_side) when is_number(other_side) do
    other_side * ratio
  end

  # A ratio to a side that is not given says nothing.
  defp ratio_in_pixels({:ratio, _ratio}, _other_side) do
    nil
  end

  defp ratio_in_pixels(side, _other_side) do
    side
  end

  defp side_in_pixels({:relative, fraction, :nearest}, source) do
    source * fraction
  end

  # The product is rounded first so that 0.29 of 100 is 29 and not 28.999….
  defp side_in_pixels({:relative, fraction, :down}, source) do
    (source * fraction * 1.0)
    |> Float.round(6)
    |> trunc()
    |> max(1)
  end

  defp side_in_pixels(side, _source) do
    side
  end

  defp gravity_in_pixels({:crop_offset, x, y}, width, height) do
    {:crop_offset, offset_in_pixels(x, width), offset_in_pixels(y, height)}
  end

  defp gravity_in_pixels(gravity, _width, _height) do
    gravity
  end

  defp offset_in_pixels({:relative, fraction}, source) do
    round(source * fraction)
  end

  defp offset_in_pixels(offset, _source) do
    offset
  end

  # `size_pct` — resize by a percentage of the source dimensions.
  # Maps to IIIF's `pct:N` size form. Computes the target pixel
  # dimensions from the source size at apply time, then delegates
  # to the standard width/height path so all the same fit /
  # gravity / face-aware logic applies.
  # A focal point in source pixels becomes a focal point relative to the
  # image, so it survives the resize; the crop is then centred on it.
  # Cloudinary works out a cover's box in whole pixels: given one side, the
  # other is rounded, and a reduction cuts whole pixels out of the image
  # before it scales them (measured on the live CDN, 2026-12-13). It comes
  # before a point in pixels becomes a fraction, which can move a centred
  # cut by a pixel.
  defp do_resize(
         %Operations.Resize{whole_pixels?: true, fit: fit, gravity: gravity} = resize,
         image
       )
       when fit in [:cover, :crop] and gravity not in [:auto, :face] and
              (not is_nil(resize.width) or not is_nil(resize.height)) do
    {target_width, target_height} = resolve_dimensions(resize, image)
    scale = max(target_width / Image.width(image), target_height / Image.height(image))

    if scale < 1 do
      cut_then_scale(image, gravity, target_width, target_height)
    else
      box = %{resize | width: target_width, height: target_height, dpr: 1, whole_pixels?: false}
      do_resize(box, image)
    end
  end

  defp do_resize(%Operations.Resize{gravity: {:pixel, x, y}} = resize, image) do
    do_resize(%{resize | gravity: pixel_focal(x, y, image)}, image)
  end

  defp do_resize(
         %Operations.Resize{gravity: :face, face_fallback: {:pixel, x, y}} = resize,
         image
       ) do
    do_resize(%{resize | face_fallback: pixel_focal(x, y, image)}, image)
  end

  # A size under one pixel is refused, as the IIIF Image API asks.
  defp do_resize(%Operations.Resize{size_pct: pct} = resize, image)
       when is_number(pct) and pct > 0 do
    case percent_resize(resize, image) do
      %Operations.Resize{width: width, height: height} when width < 1 or height < 1 ->
        {:error,
         Error.new(:invalid_option, "the requested size is less than one pixel",
           details: %{size_pct: pct, image: {Image.width(image), Image.height(image)}}
         )}

      sized ->
        do_resize(sized, image)
    end
  end

  # With one side given there is nothing to crop. The other side is rounded,
  # so covering the box would scale the image to the rounded side, up to half
  # a pixel too large, and cut the rest off.
  defp do_resize(%Operations.Resize{fit: :cover, width: width, height: height} = resize, image)
       when is_nil(width) != is_nil(height) do
    do_resize(%{resize | fit: :contain}, image)
  end

  defp do_resize(%Operations.Resize{fit: :crop, width: width, height: height} = resize, image)
       when is_nil(width) != is_nil(height) do
    do_resize(%{resize | fit: :scale_down}, image)
  end

  # `:aspect_crop` crops to the box's aspect ratio and never enlarges.
  # When the image is smaller than the box in either dimension, the
  # largest region of that aspect ratio is cut out of it unscaled;
  # otherwise, or with only one dimension, it is a `:crop`.
  defp do_resize(%Operations.Resize{fit: :aspect_crop} = resize, image) do
    {target_width, target_height} = resolve_dimensions(resize, image)
    source = {Image.width(image), Image.height(image)}

    case aspect_box(resize, source, {target_width, target_height}) do
      {^target_width, ^target_height} ->
        do_resize(%{resize | fit: :crop}, image)

      {box_width, box_height} ->
        aspect_crop(image, without_face(resize).gravity, box_width, box_height)
    end
  end

  # `:extract` cuts the box out of the image at the gravity's position,
  # without resizing.
  # `:pad_unscaled` never scales: the image is centred on a canvas the
  # size of the box, grown to hold the image where it is larger.
  defp do_resize(
         %Operations.Resize{fit: :pad_unscaled, width: width, height: height} = resize,
         image
       )
       when not is_nil(width) or not is_nil(height) do
    {target_width, target_height} = resolve_dimensions(resize, image)
    canvas_width = max(target_width, Image.width(image))
    canvas_height = max(target_height, Image.height(image))
    maybe_pad(resize, image, canvas_width, canvas_height)
  end

  # A `:pad_extract` with one side has no box to pad to, and is an ordinary
  # resize, as on ImageKit (measured on the live CDN, 2026-12-12).
  defp do_resize(
         %Operations.Resize{fit: :pad_extract, width: width, height: height} = resize,
         image
       )
       when is_nil(width) != is_nil(height) do
    do_resize(%{resize | fit: :contain, gravity: :center}, image)
  end

  # `:pad_extract` never scales and the canvas is the box: a section is cut
  # where the image is larger and padding added where it is smaller, in each
  # dimension. A section placed by its position that runs past an edge is cut
  # short there, as ImageKit does (measured on the live CDN, 2026-12-12).
  defp do_resize(
         %Operations.Resize{fit: :pad_extract, width: width, height: height} = resize,
         image
       )
       when not is_nil(width) or not is_nil(height) do
    {target_width, target_height} = resolve_dimensions(resize, image)
    gravity = without_face(resize).gravity

    with {:ok, cut} <- section(image, gravity, target_width, target_height) do
      maybe_pad(resize, cut, target_width, target_height)
    end
  end

  # `:extract` cuts a box out of the image, made no larger than the image less
  # its offset, placed and then cut short where it runs past an edge, as
  # Cloudinary and ImageKit do (measured on the live CDNs, 2026-12-13).
  defp do_resize(%Operations.Resize{fit: :extract, width: width, height: height} = resize, image)
       when not is_nil(width) or not is_nil(height) do
    {target_width, target_height} = extract_dimensions(resize, image)
    extract(image, resize, target_width, target_height)
  end

  # A cover rounds its covered side as the other fits do: down on Cloudflare
  # (measured on the live CDN, 2026-12-13). The image is stretched to the
  # rounded covering box and the box cut from it at the gravity's position. A
  # `:crop` that would enlarge, and a covering box too large to make, keep the
  # usual path.
  defp do_resize(
         %Operations.Resize{rounding: rounding, fit: fit, gravity: gravity} = resize,
         image
       )
       when rounding in [:down, :up] and fit in [:cover, :crop] and gravity not in [:auto, :face] and
              not is_nil(resize.width) and not is_nil(resize.height) do
    {target_width, target_height} = resolve_dimensions(resize, image)
    {width, height} = rounded_cover(image, {target_width, target_height}, rounding)

    if rounded_cover?(fit, image, width, height) do
      with {:ok, covering} <- stretch(image, width, height) do
        place_box(covering, resize, target_width, target_height)
      end
    else
      do_resize(%{resize | rounding: :nearest}, image)
    end
  end

  # libvips rounds the side that follows from the aspect ratio to the nearest
  # pixel and scales both sides by one factor. To round it down or up, or to
  # stretch the image to the rounded box as Cloudinary does, both sides are
  # worked out here and filled.
  defp do_resize(
         %Operations.Resize{rounding: rounding, fit: fit, gravity: gravity} = resize,
         image
       )
       when (rounding in [:down, :up] or resize.whole_pixels?) and fit in @fit_within and
              gravity != :face and
              (not is_nil(resize.width) or not is_nil(resize.height)) do
    {target_width, target_height} = resolve_dimensions(resize, image)
    {width, height} = fitted_dimensions(resize, image)
    filled = %{resize | fit: :squeeze, width: width, height: height, dpr: 1}

    with {:ok, fitted} <- do_resize(filled, image) do
      maybe_pad(resize, fitted, target_width, target_height)
    end
  end

  defp do_resize(%Operations.Resize{width: width, height: height} = resize, image)
       when not is_nil(width) or not is_nil(height) do
    {target_width, target_height} = resolve_dimensions(resize, image)

    # A fit that never enlarges takes a box of any size, and libvips does not.
    dimensions = "#{min(target_width, @unbounded)}x#{min(target_height, @unbounded)}"

    # Face-aware pre-crop. When the caller asked for
    # `gravity: :face` and `:image_vision` is loaded, narrow
    # the source to the largest detected face (with padding
    # derived from `face_zoom`) before the regular thumbnail
    # resize pass. The thumbnail then sees a face-centred
    # region and produces a face-centred thumbnail. Falls
    # through to the normal flow when face detection isn't
    # available or no face is detected — the existing
    # `:attention` saliency crop takes over.
    {prepared_image, prepared_resize} = maybe_face_aware_precrop(image, resize)

    if crop_first?(prepared_resize, prepared_image, {target_width, target_height}) do
      crop_then_fill(prepared_resize, prepared_image, {target_width, target_height})
    else
      {dimensions, options} =
        thumbnail_request(
          prepared_resize,
          prepared_image,
          target_width,
          target_height,
          dimensions
        )

      thumbnail_and_fit(prepared_image, dimensions, options, prepared_resize, {
        target_width,
        target_height
      })
    end
  end

  defp do_resize(_resize, image) do
    {:ok, image}
  end

  defp thumbnail_and_fit(image, dimensions, options, resize, {target_width, target_height}) do
    case Image.thumbnail(image, dimensions, options) do
      {:ok, thumbnailed} ->
        thumbnailed
        |> maybe_compass_crop(resize, target_width, target_height)
        |> apply_then(&maybe_pad(resize, &1, target_width, target_height))

      {:error, reason} ->
        {:error, thumbnail_error(reason)}
    end
  end

  defp thumbnail_error(reason) do
    Error.new(:pipeline_failed, "Image.thumbnail failed",
      details: %{reason: format_reason(reason)}
    )
  end

  # `:cover` scales the image until it covers the box and then crops it,
  # so a narrow box makes a huge image: 100x60000 from 640x480 is cut out of
  # 80000x60000.
  defp crop_first?(%Operations.Resize{fit: :cover}, image, target) do
    {width, height} = covering({Image.width(image), Image.height(image)}, target)
    width * height > @crop_after_resize
  end

  defp crop_first?(_resize, _image, _target) do
    false
  end

  # Cuts the part of the image that the box will show and scales that to
  # the box. The part is at least a pixel a side, and of the box's aspect
  # ratio to the nearest pixel.
  defp crop_then_fill(%Operations.Resize{gravity: gravity}, image, {target_width, target_height}) do
    source_width = Image.width(image)
    source_height = Image.height(image)
    scale = max(target_width / source_width, target_height / source_height)
    width = source_side(target_width, scale, source_width)
    height = source_side(target_height, scale, source_height)

    with {:ok, part} <- crop_part(image, unscaled_gravity(gravity, scale), width, height) do
      case Image.thumbnail(part, "#{target_width}x#{target_height}", fit: :fill) do
        {:ok, _} = success -> success
        {:error, reason} -> {:error, thumbnail_error(reason)}
      end
    end
  end

  # Cuts whole pixels of the box's aspect ratio out of the image, scales them
  # by the factor that makes the cut side its length in the box, and cuts off
  # the pixel or so that the rounded other side leaves over.
  defp cut_then_scale(image, gravity, target_width, target_height) do
    source_width = Image.width(image)
    source_height = Image.height(image)

    if target_width * source_height >= target_height * source_width do
      cut_height = whole_cut(target_height * source_width, target_width, source_height)
      top = cut_offset(gravity, :y, source_height, cut_height, source_height)
      scaled_width = max(round(source_width * target_height / cut_height), target_width)

      with {:ok, cut} <- crop(image, 0, top, source_width, cut_height),
           {:ok, scaled} <- stretch(cut, scaled_width, target_height) do
        left = cut_offset(gravity, :x, scaled_width, target_width, source_width)
        crop(scaled, left, 0, target_width, target_height)
      end
    else
      cut_width = whole_cut(target_width * source_height, target_height, source_width)
      left = cut_offset(gravity, :x, source_width, cut_width, source_width)
      scaled_height = max(round(source_height * target_width / cut_width), target_height)

      with {:ok, cut} <- crop(image, left, 0, cut_width, source_height),
           {:ok, scaled} <- stretch(cut, target_width, scaled_height) do
        top = cut_offset(gravity, :y, scaled_height, target_height, source_height)
        crop(scaled, 0, top, target_width, target_height)
      end
    end
  end

  # The box that covers the target, its covered side rounded down or up.
  defp rounded_cover(image, {target_width, target_height}, rounding) do
    source_width = Image.width(image)
    source_height = Image.height(image)

    if target_width * source_height >= target_height * source_width do
      {target_width, infer_from(target_width, source_width, source_height, rounding)}
    else
      {infer_from(target_height, source_height, source_width, rounding), target_height}
    end
  end

  defp rounded_cover?(fit, image, width, height) do
    enlarges? = width > Image.width(image) or height > Image.height(image)
    width * height <= @crop_after_resize and not (fit == :crop and enlarges?)
  end

  # The cut side, rounded down to whole pixels: at least one, at most the side.
  defp whole_cut(numerator, denominator, side) do
    numerator
    |> div(denominator)
    |> max(1)
    |> min(side)
  end

  defp stretch(image, width, height) do
    case Image.thumbnail(image, "#{width}x#{height}", fit: :fill) do
      {:ok, _} = success -> success
      {:error, reason} -> {:error, thumbnail_error(reason)}
    end
  end

  # Where a cut of `cut` pixels starts along a side of `side` pixels. A point
  # centres it, rounding half a pixel up; a point in pixels is in the image,
  # whose side is `source_side`. A compass gravity places it by the fraction
  # of the slack, rounding down.
  defp cut_offset({:pixel, x, _y}, :x, side, cut, source_side) do
    centred_on(x * side / source_side, side, cut)
  end

  defp cut_offset({:pixel, _x, y}, :y, side, cut, source_side) do
    centred_on(y * side / source_side, side, cut)
  end

  defp cut_offset({:focal_pixel, x, _y, width, _height}, :x, side, cut, _source_side) do
    centred_on(x * side / width, side, cut)
  end

  defp cut_offset({:focal_pixel, _x, y, _width, height}, :y, side, cut, _source_side) do
    centred_on(y * side / height, side, cut)
  end

  defp cut_offset({:focal, x, _y}, :x, side, cut, _source_side) do
    centred_on(side * x, side, cut)
  end

  defp cut_offset({:focal, _x, y}, :y, side, cut, _source_side) do
    centred_on(side * y, side, cut)
  end

  defp cut_offset(gravity, axis, side, cut, _source_side) do
    trunc((side - cut) * slack_fraction(gravity, axis))
  end

  defp centred_on(point, side, cut) do
    clamp_offset(round(point - cut / 2), side - cut)
  end

  defp slack_fraction({:xy, x, _y}, :x) do
    x
  end

  defp slack_fraction({:xy, _x, y}, :y) do
    y
  end

  defp slack_fraction(gravity, :x) when gravity in [:west, :north_west, :south_west] do
    0.0
  end

  defp slack_fraction(gravity, :x) when gravity in [:east, :north_east, :south_east] do
    1.0
  end

  defp slack_fraction(gravity, :y) when gravity in [:north, :north_west, :north_east] do
    0.0
  end

  defp slack_fraction(gravity, :y) when gravity in [:south, :south_west, :south_east] do
    1.0
  end

  defp slack_fraction(_gravity, _axis) do
    0.5
  end

  defp source_side(target, scale, source) do
    (target / scale)
    |> round()
    |> max(1)
    |> min(source)
  end

  # The part is as wide or as high as the image, so a thumbnail of that size
  # only crops.
  defp crop_part(image, gravity, width, height) do
    if placed_gravity?(gravity) do
      compass_crop(image, gravity, width, height)
    else
      case Image.thumbnail(image, "#{width}x#{height}",
             fit: :cover,
             crop: gravity_to_crop(gravity)
           ) do
        {:ok, _} = success -> success
        {:error, reason} -> {:error, thumbnail_error(reason)}
      end
    end
  end

  # An offset in pixels is one into the scaled image.
  defp unscaled_gravity({form, x, y}, scale) when form in [:crop_offset, :crop_center] do
    {form, unscaled_coordinate(x, scale), unscaled_coordinate(y, scale)}
  end

  defp unscaled_gravity(gravity, _scale) do
    gravity
  end

  defp unscaled_coordinate({:center, center}, scale) do
    {:center, round(center / scale)}
  end

  defp unscaled_coordinate(offset, scale) do
    round(offset / scale)
  end

  defp percent_resize(%Operations.Resize{size_pct: pct} = resize, image) do
    new_w = trunc(Image.width(image) * pct / 100)
    new_h = trunc(Image.height(image) * pct / 100)
    %{resize | size_pct: nil, width: new_w, height: new_h}
  end

  # Pre-crop helper. Returns the (possibly narrowed) image
  # plus the (possibly modified) Resize operation.  When the face
  # crop succeeds we drop the gravity to `:center` so the
  # downstream thumbnail does a centred resize on the cropped
  # region rather than re-running attention saliency.
  defp maybe_face_aware_precrop(
         image,
         %Operations.Resize{gravity: :face, face_zoom: face_zoom} = resize
       ) do
    case Image.Plug.FaceAware.face_crop(image, face_zoom) do
      {:ok, cropped} ->
        {cropped, %{resize | gravity: :center}}

      {:error, _reason} ->
        {image, without_face(resize)}
    end
  end

  defp maybe_face_aware_precrop(image, resize) do
    {image, resize}
  end

  # A point in pixels keeps the size of the image it is in, so that the image
  # it is placed on, at that size or scaled, takes it without a fraction
  # between: 22 * (15 / 22) is 14.999999999999998.
  defp pixel_focal(x, y, image) do
    width = Image.width(image)
    height = Image.height(image)
    {:focal_pixel, min(x, width), min(y, height), width, height}
  end

  # Where no face is found, or face detection is not loaded, the gravity
  # each CDN falls back to takes the place of `:face`.
  defp without_face(%Operations.Resize{gravity: :face, face_fallback: fallback} = resize) do
    %{resize | gravity: fallback}
  end

  defp without_face(resize) do
    resize
  end

  defp resolve_dimensions(
         %Operations.Resize{width: width, height: height, dpr: dpr} = resize,
         image
       ) do
    {source_width, source_height} = {Image.width(image), Image.height(image)}
    width = scaled_side(width, source_width, dpr)
    height = scaled_side(height, source_height, dpr)

    # A missing side is worked out from the scaled one, so it is rounded once.
    {width || infer_from(height, source_height, source_width, resize.rounding),
     height || infer_from(width, source_width, source_height, resize.rounding)}
  end

  defp fitted_dimensions(%Operations.Resize{fit: fit, rounding: rounding} = resize, image) do
    source = {source_width, source_height} = {Image.width(image), Image.height(image)}
    {width, height} = box_sides(resize, source)

    {fitted_width, _fitted_height} =
      fitted =
      if width_binds?(width, height, source_width, source_height) do
        {width, infer_from(width, source_width, source_height, rounding)}
      else
        {infer_from(height, source_height, source_width, rounding), height}
      end

    cond do
      fit in [:scale_down, :pad_scale_down] and fitted_width >= source_width -> source
      fit == :scale_up and fitted_width < source_width -> source
      true -> fitted
    end
  end

  # The box a fit within it is worked out in. Rounded toward the image's
  # own sides, both are found, a missing one from the aspect ratio, so the
  # side that binds may be either. The resize has at least one side.
  defp box_sides(%Operations.Resize{box_rounding: :toward_source} = resize, source) do
    {source_width, source_height} = source
    {width, height} = exact_box(resize, source)
    {toward(width, source_width), toward(height, source_height)}
  end

  defp box_sides(resize, {source_width, source_height}) do
    {scaled_side(resize.width, source_width, resize.dpr),
     scaled_side(resize.height, source_height, resize.dpr)}
  end

  defp exact_box(%Operations.Resize{width: width, height: height, dpr: dpr}, source) do
    {source_width, source_height} = source

    case {exact_side(width, source_width, dpr), exact_side(height, source_height, dpr)} do
      {width, nil} -> {width, width * source_height / source_width}
      {nil, height} -> {height * source_width / source_height, height}
      box -> box
    end
  end

  defp exact_side(nil, _source, _dpr) do
    nil
  end

  defp exact_side(:auto, source, dpr) do
    source * dpr
  end

  defp exact_side(side, _source, dpr) when is_number(side) do
    side * dpr
  end

  # Rounded to six places first, so that a side that is a whole number but
  # for the error of a float product is that number.
  defp toward(side, source) do
    exact = Float.round(side * 1.0, 6)

    cond do
      exact < source -> max(ceil(exact), 1)
      exact > source -> floor(exact)
      true -> source
    end
  end

  # Whether the width is the side that limits the scale.
  defp width_binds?(_width, nil, _source_width, _source_height) do
    true
  end

  defp width_binds?(nil, _height, _source_width, _source_height) do
    false
  end

  defp width_binds?(width, height, source_width, source_height) do
    width * source_height <= height * source_width
  end

  defp scaled_side(nil, _source, _dpr) do
    nil
  end

  defp scaled_side(:auto, source, dpr) do
    whole_side(source * dpr)
  end

  defp scaled_side(side, _source, dpr) when is_number(side) do
    whole_side(side * dpr)
  end

  defp whole_side(side) do
    max(round(side), 1)
  end

  defp infer_from(other_dim, source_other_dim, source_dim, :nearest) do
    max(round(source_dim * other_dim / source_other_dim), 1)
  end

  defp infer_from(other_dim, source_other_dim, source_dim, :down) do
    max(div(source_dim * other_dim, source_other_dim), 1)
  end

  defp infer_from(other_dim, source_other_dim, source_dim, :up) do
    div(source_dim * other_dim + source_other_dim - 1, source_other_dim)
  end

  # A cover or crop with the crop placed by a gravity is scaled until it
  # covers the box, by the side that binds, and `maybe_compass_crop/4` then
  # cuts the target out at the gravity's position. libvips' own crop is for
  # saliency: it rounds the middle of an odd margin down, and the CDNs round
  # it up.
  defp thumbnail_request(
         %Operations.Resize{fit: fit, gravity: gravity} = resize,
         image,
         tw,
         th,
         dims
       )
       when fit in [:cover, :crop] do
    cond do
      not placed_gravity?(gravity) ->
        {dims, thumbnail_options(resize)}

      tw * Image.height(image) >= th * Image.width(image) ->
        {min(tw, @unbounded), [height: @unbounded] ++ covering_options(fit)}

      true ->
        {@unbounded, [height: min(th, @unbounded)] ++ covering_options(fit)}
    end
  end

  # `:outside` scales the image to cover the box without cropping.
  defp thumbnail_request(%Operations.Resize{fit: :outside}, image, tw, th, _dimensions) do
    {width, height} = covering({Image.width(image), Image.height(image)}, {tw, th})
    {"#{width}x#{height}", [fit: :contain]}
  end

  # A box with one side given is fitted by that side alone. Inferring the
  # other side rounds it, and the rounded side could bind instead: 400
  # wide from 1000×666 would come out 399×266.
  defp thumbnail_request(
         %Operations.Resize{fit: fit, height: nil} = resize,
         _image,
         tw,
         _th,
         _dims
       )
       when fit in @fit_within do
    {min(tw, @unbounded), [height: @unbounded] ++ thumbnail_options(resize)}
  end

  defp thumbnail_request(
         %Operations.Resize{fit: fit, width: nil} = resize,
         _image,
         _tw,
         th,
         _dims
       )
       when fit in @fit_within do
    {@unbounded, [height: min(th, @unbounded)] ++ thumbnail_options(resize)}
  end

  defp thumbnail_request(resize, _image, _target_width, _target_height, dimensions) do
    {dimensions, thumbnail_options(resize)}
  end

  # `:crop` never enlarges.
  defp covering_options(:crop) do
    [fit: :contain, resize: :down]
  end

  defp covering_options(:cover) do
    [fit: :contain]
  end

  # Whether the crop is placed here, rather than by libvips' saliency.
  defp placed_gravity?(gravity) do
    gravity not in [:auto, :face, :entropy, :attention]
  end

  defp thumbnail_options(%Operations.Resize{fit: :contain}) do
    [fit: :contain]
  end

  defp thumbnail_options(%Operations.Resize{fit: :cover, gravity: gravity}) do
    [fit: :cover, crop: gravity_to_crop(gravity)]
  end

  defp thumbnail_options(%Operations.Resize{fit: :crop, gravity: gravity}) do
    [fit: :cover, crop: gravity_to_crop(gravity), resize: :down]
  end

  defp thumbnail_options(%Operations.Resize{fit: :scale_down}) do
    [fit: :contain, resize: :down]
  end

  defp thumbnail_options(%Operations.Resize{fit: fit}) when fit in [:pad, :pad_extend] do
    [fit: :contain]
  end

  defp thumbnail_options(%Operations.Resize{fit: :pad_scale_down}) do
    [fit: :contain, resize: :down]
  end

  defp thumbnail_options(%Operations.Resize{fit: :scale_up}) do
    [fit: :contain, resize: :up]
  end

  defp thumbnail_options(%Operations.Resize{fit: :squeeze}) do
    [fit: :fill]
  end

  # libvips' own crop serves the gravities it finds by saliency, and the face
  # crop when there is no face to find.
  defp gravity_to_crop(gravity) when gravity in [:auto, :face] do
    :attention
  end

  defp gravity_to_crop(_other) do
    :center
  end

  # Cuts the target out of a covering image, for the gravities placed here.
  # For the others libvips has already cropped it.
  defp maybe_compass_crop(
         image,
         %Operations.Resize{fit: fit, gravity: gravity} = resize,
         target_w,
         target_h
       )
       when fit in [:cover, :crop] do
    if placed_gravity?(gravity) do
      place_box(image, resize, target_w, target_h)
    else
      {:ok, image}
    end
  end

  defp maybe_compass_crop(image, _resize, _target_w, _target_h) do
    {:ok, image}
  end

  # A box placed by a compass gravity is cut where an `:extract` box would be:
  # at an edge, or in the middle with a spare pixel before it unless the
  # provider puts it after.
  defp place_box(image, %Operations.Resize{gravity: gravity} = resize, width, height)
       when gravity in @compass do
    x = Operations.Resize.extract_position(resize, :x)
    y = Operations.Resize.extract_position(resize, :y)
    extract_span(image, x, y, width, height)
  end

  # A point places the box at whole pixels, a half pixel rounding up, or
  # down on an axis whose position is `{:center_down, _}` (imgix, measured on
  # the live CDN, 2026-12-13).
  defp place_box(image, %Operations.Resize{gravity: {form, fx, fy}} = resize, width, height)
       when form in [:focal, :xy] do
    image_width = Image.width(image)
    image_height = Image.height(image)
    x = point_start(form, fx, image_width, width, resize.x_position)
    y = point_start(form, fy, image_height, height, resize.y_position)

    case Image.crop(image, x, y, min(width, image_width), min(height, image_height)) do
      {:ok, _} = success -> success
      {:error, reason} -> {:error, operation_error("crop", reason)}
    end
  end

  defp place_box(image, %Operations.Resize{gravity: gravity}, width, height) do
    compass_crop(image, gravity, width, height)
  end

  defp point_start(:focal, fraction, side, box, position) do
    clamp_offset(round_half(side * fraction - box / 2, position), side - box)
  end

  defp point_start(:xy, fraction, side, box, position) do
    clamp_offset(round_half((side - box) * fraction, position), side - box)
  end

  defp round_half(value, {:center_down, _offset}) do
    ceil(value - 0.5)
  end

  defp round_half(value, _position) do
    round(value)
  end

  # A centre is the corner half the box before it, and a box that then runs
  # past the right or bottom edge is cut short there, as one given by its
  # corner is (measured on ImageKit, 2026-12-13).
  defp extract(image, %Operations.Resize{gravity: {form, x, y}}, box_width, box_height)
       when form in [:crop_offset, :crop_center] do
    left = crop_corner(form, x, box_width)
    top = crop_corner(form, y, box_height)
    extract_span(image, {:start, left}, {:start, top}, box_width, box_height)
  end

  # A box placed by `:face` is centred on the largest face, and moved back
  # into the image where it would run past an edge.
  defp extract(image, %Operations.Resize{gravity: :face} = resize, box_width, box_height) do
    case Image.Plug.FaceAware.largest_face(image) do
      {:ok, face} ->
        x = on_face(face, 0, Image.width(image), box_width)
        y = on_face(face, 1, Image.height(image), box_height)
        extract_span(image, {:start, x}, {:start, y}, box_width, box_height)

      {:error, _reason} ->
        extract(image, without_face(resize), box_width, box_height)
    end
  end

  # A box placed by `:auto` is cut where libvips' attention measure finds
  # the most interest.
  defp extract(image, %Operations.Resize{gravity: :auto}, box_width, box_height) do
    smart_crop(image, box_width, box_height)
  end

  defp extract(image, %Operations.Resize{gravity: gravity} = resize, box_width, box_height)
       when gravity in @compass do
    x = Operations.Resize.extract_position(resize, :x)
    y = Operations.Resize.extract_position(resize, :y)
    extract_span(image, x, y, box_width, box_height)
  end

  defp extract(image, %Operations.Resize{gravity: gravity}, box_width, box_height) do
    compass_crop(image, gravity, box_width, box_height)
  end

  # The start of a box centred on a face along one axis (0 for x, 1 for y),
  # kept in the image.
  defp on_face(face, axis, side, box) do
    start = elem(face, axis)
    length = elem(face, axis + 2)
    centred = round(start + length / 2 - box / 2)

    centred
    |> min(side - box)
    |> max(0)
  end

  defp extract_span(image, x, y, box_width, box_height) do
    {left, width} = span(x, Image.width(image), box_width)
    {top, height} = span(y, Image.height(image), box_height)

    if width > 0 and height > 0 do
      crop(image, left, top, width, height)
    else
      {:error,
       Error.new(:invalid_option, "the crop is outside the image",
         details: %{width: Image.width(image), height: Image.height(image)}
       )}
    end
  end

  # The start and length of the part of a box that is in the image, on one
  # axis. The box is no larger than the image less the offset.
  defp span({align, offset}, side, box) do
    box = min(box, side - offset)
    start = span_start(align, offset, side, box)
    first = max(start, 0)

    {first, min(start + box, side) - first}
  end

  defp span_start(:start, offset, _side, _box) do
    offset
  end

  defp span_start(:end, offset, side, box) do
    side - box - offset
  end

  defp span_start(:center, offset, side, box) do
    div(side - box, 2) + offset
  end

  defp span_start(:center_down, offset, side, box) do
    div(side - box, 2) + offset
  end

  defp span_start(:center_up, offset, side, box) do
    div(side - box + 1, 2) + offset
  end

  defp crop(image, left, top, width, height) do
    case Image.crop(image, left, top, width, height) do
      {:ok, _} = success -> success
      {:error, reason} -> {:error, operation_error("crop", reason)}
    end
  end

  defp aspect_crop(image, :auto, box_width, box_height) do
    smart_crop(image, box_width, box_height)
  end

  defp aspect_crop(image, gravity, box_width, box_height) do
    compass_crop(image, gravity, box_width, box_height)
  end

  defp smart_crop(image, box_width, box_height) do
    case Image.smart_crop(
           image,
           min(box_width, Image.width(image)),
           min(box_height, Image.height(image))
         ) do
      {:ok, _cropped} = success -> success
      {:error, reason} -> {:error, operation_error("crop", reason)}
    end
  end

  defp compass_crop(image, gravity, target_w, target_h) do
    width = Image.width(image)
    height = Image.height(image)
    {x, y} = focal_offset(gravity, width, height, target_w, target_h)

    case Image.crop(image, x, y, min(target_w, width), min(target_h, height)) do
      {:ok, _} = success -> success
      {:error, reason} -> {:error, operation_error("crop", reason)}
    end
  end

  # The section `:pad_extract` cuts: where libvips' attention measure finds
  # the most interest for `:auto`, otherwise at its position.
  defp section(image, :auto, target_width, target_height) do
    smart_crop(image, target_width, target_height)
  end

  defp section(image, gravity, target_width, target_height) do
    {width, height} = {Image.width(image), Image.height(image)}
    {x, y} = section_offset(gravity, width, height, target_width, target_height)
    cut_width = min(target_width, width - x)
    cut_height = min(target_height, height - y)
    compass_crop(image, {:crop_offset, x, y}, cut_width, cut_height)
  end

  # The corner of the section that `:pad_extract` cuts. A position given in
  # pixels is kept, as long as it is in the image.
  defp section_offset({form, x, y}, width, height, target_width, target_height)
       when form in [:crop_offset, :crop_center] do
    {clamp_offset(crop_corner(form, x, target_width), width - 1),
     clamp_offset(crop_corner(form, y, target_height), height - 1)}
  end

  defp section_offset(gravity, width, height, target_width, target_height) do
    focal_offset(gravity, width, height, target_width, target_height)
  end

  defp focal_offset(:north, w, _h, tw, _th) do
    {center_x(w, tw), 0}
  end

  defp focal_offset(:south, w, h, tw, th) do
    {center_x(w, tw), max(h - th, 0)}
  end

  defp focal_offset(:east, w, h, tw, th) do
    {max(w - tw, 0), center_y(h, th)}
  end

  defp focal_offset(:west, _w, h, _tw, th) do
    {0, center_y(h, th)}
  end

  defp focal_offset(:north_east, w, _h, tw, _th) do
    {max(w - tw, 0), 0}
  end

  defp focal_offset(:north_west, _w, _h, _tw, _th) do
    {0, 0}
  end

  defp focal_offset(:south_east, w, h, tw, th) do
    {max(w - tw, 0), max(h - th, 0)}
  end

  defp focal_offset(:south_west, _w, h, _tw, th) do
    {0, max(h - th, 0)}
  end

  defp focal_offset({:xy, fx, fy}, w, h, tw, th) do
    x =
      clamp_offset(round((w - tw) * fx), w - tw)

    y =
      clamp_offset(round((h - th) * fy), h - th)

    {x, y}
  end

  defp focal_offset({:focal, fx, fy}, w, h, tw, th) do
    x =
      clamp_offset(round(w * fx - tw / 2), w - tw)

    y =
      clamp_offset(round(h * fy - th / 2), h - th)

    {x, y}
  end

  defp focal_offset({:focal_pixel, x, y, width, height}, w, h, tw, th) do
    {clamp_offset(round(x * w / width - tw / 2), w - tw),
     clamp_offset(round(y * h / height - th / 2), h - th)}
  end

  defp focal_offset({form, x, y}, w, h, tw, th) when form in [:crop_offset, :crop_center] do
    {clamp_offset(crop_corner(form, x, tw), w - tw),
     clamp_offset(crop_corner(form, y, th), h - th)}
  end

  defp focal_offset(_other, w, h, tw, th) do
    {center_x(w, tw), center_y(h, th)}
  end

  # The corner of a box on one axis: an offset is the corner, and a centre,
  # all of `:crop_center` or a `{:center, centre}` of `:crop_offset`, is half
  # the box after it. A corner before the image is at its edge.
  defp crop_corner(:crop_center, centre, box) do
    crop_corner(:crop_offset, {:center, centre}, box)
  end

  defp crop_corner(:crop_offset, {:center, centre}, box) do
    max(round(centre - box / 2), 0)
  end

  defp crop_corner(:crop_offset, offset, _box) do
    offset
  end

  # Half a pixel rounds up (measured on ImageKit, Cloudflare and Cloudinary's
  # `c_crop`, 2026-12-12).
  defp center_x(w, tw) do
    max(div(w - tw + 1, 2), 0)
  end

  defp center_y(h, th) do
    max(div(h - th + 1, 2), 0)
  end

  defp clamp_offset(value, _max) when value < 0 do
    0
  end

  defp clamp_offset(value, max) when value > max do
    max(max, 0)
  end

  defp clamp_offset(value, _max) do
    value
  end

  defp maybe_pad(%Operations.Resize{fit: fit} = resize, image, width, height)
       when fit in @pad_fits do
    color = pad_color(resize, image)

    x = pad_offset(resize.x_position, Image.width(image), width)
    y = pad_offset(resize.y_position, Image.height(image), height)

    with {:ok, base} <- pad_base(image, color) do
      place_in_box(base, {x, y}, {width, height}, color)
    end
  end

  # `:pad_extend` repeats the edge pixels into the rest of the box. A
  # half-pixel offset rounds up, as imgix's `fit=clamp` does.
  defp maybe_pad(%Operations.Resize{fit: :pad_extend}, image, width, height) do
    x = div(width - Image.width(image) + 1, 2)
    y = div(height - Image.height(image) + 1, 2)

    case Image.embed(image, width, height, x: x, y: y, extend_mode: :copy) do
      {:ok, _} = success ->
        success

      {:error, reason} ->
        {:error,
         Error.new(:pipeline_failed, "Image.embed (extend) failed",
           details: %{reason: format_reason(reason)}
         )}
    end
  end

  defp maybe_pad(_resize, image, _width, _height) do
    {:ok, image}
  end

  # Where a side of the image starts in its box. An image that is moved out of
  # the box is no further away than its edge, so the canvas stays small.
  defp pad_offset({align, offset}, size, box) do
    align
    |> aligned_offset(box - size, offset)
    |> max(-size)
    |> min(box)
  end

  defp aligned_offset(:start, _slack, offset) do
    offset
  end

  defp aligned_offset(:end, slack, offset) do
    slack - offset
  end

  defp aligned_offset(:center, slack, offset) do
    div(slack, 2) + offset
  end

  defp aligned_offset(:center_down, slack, offset) do
    div(slack, 2) + offset
  end

  defp aligned_offset(:center_up, slack, offset) do
    div(slack + 1, 2) + offset
  end

  # Where the image runs past the box, it is embedded on a canvas that holds
  # both, and the box is cut out of that.
  defp place_in_box(image, {x, y}, {width, height}, color) do
    left = max(-x, 0)
    top = max(-y, 0)
    canvas_width = left + max(width, x + Image.width(image))
    canvas_height = top + max(height, y + Image.height(image))
    options = [x: x + left, y: y + top, background: color]

    with {:ok, padded} <- embed_padded(image, canvas_width, canvas_height, options) do
      cut_box(padded, left, top, width, height)
    end
  end

  defp embed_padded(image, width, height, options) do
    case Image.embed(image, width, height, options) do
      {:ok, _} = success -> success
      {:error, reason} -> {:error, operation_error("pad", reason)}
    end
  end

  defp cut_box(image, left, top, width, height) do
    if Image.width(image) == width and Image.height(image) == height do
      {:ok, image}
    else
      case Image.crop(image, left, top, width, height) do
        {:ok, _} = success -> success
        {:error, reason} -> {:error, operation_error("pad", reason)}
      end
    end
  end

  defp pad_color(%Operations.Resize{background: nil, clear_padding?: clear?}, image) do
    if clear? and Image.has_alpha?(image) do
      :transparent
    else
      :white
    end
  end

  defp pad_color(%Operations.Resize{background: background}, _image) do
    background
  end

  # The image to pad: given an alpha band when the padding colour has
  # transparency, which `Image.embed/4` keeps only on an image with one.
  defp pad_base(image, color) do
    with {:ok, image} <- in_color(image, color),
         {:ok, with_alpha} <- ensure_layer_alpha(image),
         {:ok, opacity} <- color_opacity(with_alpha, color) do
      if Image.has_alpha?(image) or opacity == 1 do
        {:ok, image}
      else
        {:ok, with_alpha}
      end
    end
  end

  # The opacity of a colour, from 0 to 1. Full opacity is 255 in an 8-bit
  # image, but 65535 or 1.0 in others.
  defp color_opacity(image_with_alpha, color) do
    case Image.Pixel.to_pixel(image_with_alpha, color) do
      {:ok, pixel} ->
        {:ok, List.last(pixel) / Image.Pixel.alpha_for!(image_with_alpha, :opaque)}

      {:error, reason} ->
        {:error, operation_error("colour", reason)}
    end
  end

  # Only a transparent image shows its background.
  defp background_base(image, color) do
    if Image.has_alpha?(image) do
      in_color(image, color)
    else
      {:ok, image}
    end
  end

  # A colour behind the transparent parts of an image. A translucent one leaves
  # them translucent.
  defp fill_behind(image, color, what) do
    opacity = opacity(color)

    cond do
      opacity >= 1.0 or not Image.has_alpha?(image) -> flatten(image, color, what)
      opacity <= 0.0 -> {:ok, image}
      true -> lay_over(image, color, what)
    end
  end

  # Gives the colour to the pixels that are wholly transparent.
  defp fill_transparent(image, color) do
    if Image.has_alpha?(image) do
      with {:ok, image} <- in_color(image, color) do
        filled_clear(fill_clear(image, color))
      end
    else
      {:ok, image}
    end
  end

  defp filled_clear({:ok, _image} = success) do
    success
  end

  defp filled_clear({:error, reason}) do
    {:error, operation_error("background", reason)}
  end

  defp fill_clear(image, color) do
    alpha = image[Image.bands(image) - 1]

    with {:ok, fill} <- Image.new(image, color: color),
         {:ok, clear} <-
           Vix.Vips.Operation.relational_const(alpha, :VIPS_OPERATION_RELATIONAL_EQUAL, [0.0]) do
      Vix.Vips.Operation.ifthenelse(clear, fill, image)
    end
  end

  defp flatten(image, color, what) do
    case Image.flatten(image, background: color) do
      {:ok, _} = success -> success
      {:error, reason} -> {:error, operation_error(what, reason)}
    end
  end

  defp lay_over(image, color, what) do
    case compose_over(image, color) do
      {:ok, _} = success -> success
      {:error, reason} -> {:error, operation_error(what, reason)}
    end
  end

  defp compose_over(image, color) do
    with {:ok, fill} <- Image.new(image, color: color) do
      Image.compose(fill, image)
    end
  end

  # What a translucent colour becomes in a JPEG differs by CDN: see
  # `Operations.Background`.
  defp fill_jpeg(image, color, :blend) do
    fill_behind(image, color, "background")
  end

  defp fill_jpeg(image, color, :opaque) do
    flatten(image, color, "background")
  end

  defp fill_jpeg(image, color, :drop_opacity) do
    if Image.has_alpha?(image) do
      with {:ok, filled} <- fill_behind(image, color, "background") do
        drop_opacity(filled, color)
      end
    else
      {:ok, image}
    end
  end

  # A pixel that is still clear has no colour of its own.
  defp drop_opacity(filled, color) do
    {colours, alpha} = Image.split_alpha(filled)

    if opacity(color) > 0.0 do
      {:ok, colours}
    else
      with {:ok, flat} <- flatten(filled, color, "background"),
           {:ok, clear} <-
             Vix.Vips.Operation.relational_const(alpha, :VIPS_OPERATION_RELATIONAL_EQUAL, [0.0]) do
        Vix.Vips.Operation.ifthenelse(clear, flat, colours)
      end
    end
  end

  defp jpeg_padding(
         %Operations.Resize{opaque_jpeg_padding?: true, background: color} = resize,
         options
       )
       when is_binary(color) do
    if jpeg?(options) do
      %{resize | background: opaque(color)}
    else
      resize
    end
  end

  defp jpeg_padding(resize, _options) do
    resize
  end

  defp jpeg?(options) do
    Keyword.get(options, :output_format) in [:jpeg, :baseline_jpeg]
  end

  # A colour that is not one is opaque, and fails where it is used.
  defp opacity(color) do
    case Color.new(color) do
      {:ok, %{alpha: alpha}} when is_number(alpha) -> alpha
      _other -> 1.0
    end
  end

  defp opaque(color) do
    case Color.new(color) do
      {:ok, parsed} -> Color.to_hex!(%{parsed | alpha: nil})
      {:error, _reason} -> color
    end
  end

  # A greyscale image has to be in colour before it can take one.
  defp in_color(image, color) do
    if Image.colorspace(image) in [:bw, :grey16] and not grey?(color) do
      case Image.to_colorspace(image, :srgb) do
        {:ok, _} = success -> success
        {:error, reason} -> {:error, operation_error("colour", reason)}
      end
    else
      {:ok, image}
    end
  end

  defp grey?(color) do
    case Color.new(color) do
      {:ok, %Color.SRGB{r: same, g: same, b: same}} -> true
      _other -> false
    end
  end

  # ---------- Pixel limit ----------

  # The dimensions an operation will produce, computed from the operation and the
  # input's header before the operation runs. Only operations that set the output
  # size are projected; every other operation returns `:unchanged`, and the
  # growth backstop in `run_operation/3` covers it.
  defp projected_dimensions(%Operations.Resize{size_pct: pct} = resize, image)
       when is_number(pct) and pct > 0 do
    projected_dimensions(percent_resize(resize, image), image)
  end

  defp projected_dimensions(%Operations.Resize{width: width, height: height} = resize, image)
       when not is_nil(width) or not is_nil(height) do
    resize =
      resize
      |> in_pixels(image)
      |> cap_box(image)

    target = resolve_dimensions(resize, image)
    resized_dimensions(resize, {Image.width(image), Image.height(image)}, target)
  end

  defp projected_dimensions(%Operations.Border{placement: :inside}, _image) do
    :unchanged
  end

  defp projected_dimensions(%Operations.Border{} = border, image) do
    {Image.width(image) + border.left + border.right,
     Image.height(image) + border.top + border.bottom}
  end

  defp projected_dimensions(%Operations.Rotate{zoom: true}, _image) do
    :unchanged
  end

  defp projected_dimensions(%Operations.Rotate{angle: angle}, image) do
    rotated_dimensions(Image.width(image), Image.height(image), angle)
  end

  defp projected_dimensions(_op, _image) do
    :unchanged
  end

  # A face-aware pre-crop changes the source aspect ratio before a
  # `:contain` or `:scale_down` thumbnail, so bound those by the
  # target box. `:crop` never upscales and never exceeds the box.
  # `:cover`, `:pad` and `:squeeze` produce the target box exactly.
  defp resized_dimensions(%Operations.Resize{fit: fit, gravity: :face}, _source, target)
       when fit in [:contain, :scale_down] do
    target
  end

  defp resized_dimensions(%Operations.Resize{fit: :contain}, source, target) do
    contained(source, target)
  end

  defp resized_dimensions(
         %Operations.Resize{fit: :scale_down},
         {source_w, source_h} = source,
         target
       ) do
    {contained_w, contained_h} = contained(source, target)
    {min(contained_w, source_w), min(contained_h, source_h)}
  end

  defp resized_dimensions(
         %Operations.Resize{fit: :scale_up},
         {source_w, _source_h} = source,
         target
       ) do
    {contained_w, _contained_h} = contained = contained(source, target)

    if contained_w >= source_w do
      contained
    else
      source
    end
  end

  defp resized_dimensions(
         %Operations.Resize{fit: :pad_unscaled},
         {source_w, source_h},
         {target_w, target_h}
       ) do
    {max(source_w, target_w), max(source_h, target_h)}
  end

  defp resized_dimensions(
         %Operations.Resize{fit: :crop},
         {source_w, source_h},
         {target_w, target_h}
       ) do
    {min(source_w, target_w), min(source_h, target_h)}
  end

  defp resized_dimensions(%Operations.Resize{fit: :aspect_crop} = resize, source, target) do
    resized_dimensions(%{resize | fit: :crop}, source, aspect_box(resize, source, target))
  end

  defp resized_dimensions(%Operations.Resize{fit: :outside}, source, target) do
    covering(source, target)
  end

  defp resized_dimensions(
         %Operations.Resize{fit: :extract} = resize,
         {source_w, source_h},
         _target
       ) do
    {width, height} = extract_box(resize, source_w, source_h)
    {min(width, source_w), min(height, source_h)}
  end

  defp resized_dimensions(%Operations.Resize{}, _source, target) do
    target
  end

  # The target box, scaled down until it fits within the source, when
  # both of its dimensions were given.
  defp aspect_box(%Operations.Resize{width: width, height: height}, {source_w, source_h}, target)
       when is_number(width) and is_number(height) do
    {target_w, target_h} = target
    scale = Enum.min([1.0, source_w / target_w, source_h / target_h])

    {min(max(round(target_w * scale), 1), source_w),
     min(max(round(target_h * scale), 1), source_h)}
  end

  defp aspect_box(_resize, _source, target) do
    target
  end

  # The smallest size of the same aspect ratio that covers the target.
  # Rounding cannot take a side below the integer target it covers.
  defp covering({source_w, source_h}, {target_w, target_h}) do
    scale = max(target_w / source_w, target_h / source_h)
    {max(round(source_w * scale), 1), max(round(source_h * scale), 1)}
  end

  defp extract_dimensions(resize, image) do
    extract_box(resize, Image.width(image), Image.height(image))
  end

  # A side `:extract` is not given follows the other by the aspect ratio of the
  # image (measured on Cloudinary and ImageKit, 2026-12-13).
  defp extract_box(%Operations.Resize{width: width, height: height, dpr: dpr}, source_w, source_h) do
    case {extract_side(width, dpr), extract_side(height, dpr)} do
      {nil, nil} -> {source_w, source_h}
      {box_width, nil} -> {box_width, whole_side(box_width * source_h / source_w)}
      {nil, box_height} -> {whole_side(box_height * source_w / source_h), box_height}
      box -> box
    end
  end

  defp extract_side(side, dpr) when is_number(side) do
    whole_side(side * dpr)
  end

  defp extract_side(_side, _dpr) do
    nil
  end

  defp contained({source_w, source_h}, {target_w, target_h}) do
    scale = min(target_w / source_w, target_h / source_h)
    {max(round(source_w * scale), 1), max(round(source_h * scale), 1)}
  end

  defp trim_options(threshold, nil) do
    [threshold: threshold]
  end

  defp trim_options(threshold, color) do
    [threshold: threshold, background: color]
  end

  # A quarter turn is lossless. Any other angle exposes corners, which
  # `{:corners, :transparent}` leaves transparent: an alpha band is added
  # first so libvips' zero fill is transparent rather than black. A
  # zoomed rotation crops the corners away, so it keeps the bands as
  # they are.
  defp rotate(image, angle, corners) do
    case rotate_with_corners(image, angle * 1.0, corners) do
      {:ok, _} = success -> success
      {:error, reason} -> {:error, operation_error("rotate", reason)}
    end
  end

  defp rotate_with_corners(image, angle, {:corners, color}) do
    if quarter_turn?(angle) or Image.has_alpha?(image) do
      Image.rotate(image, angle, background: color)
    else
      with {:ok, with_alpha} <- Image.add_alpha(image, :opaque) do
        Image.rotate(with_alpha, angle, background: color)
      end
    end
  end

  defp rotate_with_corners(image, angle, :keep_bands) do
    Image.rotate(image, angle)
  end

  defp corner_color(%Operations.Rotate{jpeg_corners: color}, _image, format)
       when is_binary(color) and format in [:jpeg, :baseline_jpeg] do
    color
  end

  defp corner_color(%Operations.Rotate{opaque_corners: color}, image, _format)
       when is_binary(color) do
    if Image.has_alpha?(image) do
      :transparent
    else
      color
    end
  end

  defp corner_color(_rotate, _image, _format) do
    :transparent
  end

  defp quarter_turn?(angle) do
    angle == trunc(angle) and rem(trunc(angle), 90) == 0
  end

  # Crops the rotated image to the largest centred rectangle of the
  # original `width` × `height` aspect ratio inside the rotated picture,
  # less the pixel at each edge that interpolation blends with the
  # exposed corner, then scales it to `width` × `height`.
  defp zoom_to_frame(rotated, width, height, angle) do
    radians = angle * :math.pi() / 180
    cosine = abs(:math.cos(radians))
    sine = abs(:math.sin(radians))

    scale =
      min(width / (width * cosine + height * sine), height / (width * sine + height * cosine))

    crop_width = max(floor(width * scale) - 2, 1)
    crop_height = max(floor(height * scale) - 2, 1)
    left = div(Image.width(rotated) - crop_width, 2)
    top = div(Image.height(rotated) - crop_height, 2)

    with {:ok, cropped} <- Image.crop(rotated, left, top, crop_width, crop_height) do
      case Image.resize(cropped, width / crop_width, vertical_scale: height / crop_height) do
        {:ok, _} = success -> success
        {:error, reason} -> {:error, operation_error("rotate", reason)}
      end
    end
  end

  # The bounding box of a `width` × `height` image rotated by `angle`
  # degrees, which is what libvips' affine rotate allocates.
  defp rotated_dimensions(width, height, angle) do
    radians = angle * :math.pi() / 180
    cosine = abs(:math.cos(radians))
    sine = abs(:math.sin(radians))

    {ceil(width * cosine + height * sine - 1.0e-9), ceil(width * sine + height * cosine - 1.0e-9)}
  end

  defp check_projected(:unchanged, _max_pixels, _op) do
    :ok
  end

  defp check_projected({width, height}, _max_pixels, operation)
       when width > @unbounded or height > @unbounded do
    {:error,
     Error.new(
       :output_too_large,
       "the requested output of #{width}x#{height} pixels has a side over #{@unbounded} pixels",
       details: %{
         operation: operation_name(operation),
         width: width,
         height: height,
         max_side: @unbounded
       }
     )}
  end

  defp check_projected(_dimensions, nil, _op) do
    :ok
  end

  defp check_projected({width, height}, max_pixels, operation) do
    if width * height > max_pixels do
      {:error, output_too_large(operation, width, height, max_pixels)}
    else
      :ok
    end
  end

  defp check_growth(_input, _output, nil, _op) do
    :ok
  end

  defp check_growth(input, output, max_pixels, operation) do
    width = Image.width(output)
    height = Image.height(output)
    pixels = width * height

    if pixels > max_pixels and pixels > Image.width(input) * Image.height(input) do
      {:error, output_too_large(operation, width, height, max_pixels)}
    else
      :ok
    end
  end

  defp output_too_large(operation, width, height, max_pixels) do
    Error.new(
      :output_too_large,
      "the requested output of #{width}x#{height} pixels exceeds the limit of #{max_pixels} pixels",
      details: %{
        operation: operation_name(operation),
        width: width,
        height: height,
        max_pixels: max_pixels
      }
    )
  end

  defp operation_name(%Operations.Draw.Layer{}) do
    "Draw"
  end

  defp operation_name(operation) do
    operation.__struct__
    |> Module.split()
    |> List.last()
  end

  # Image operations return `{:error, %Image.Error{message: binary}}`
  # on failure.
  defp format_reason(%{message: message}) when is_binary(message) do
    message
  end

  defp format_reason(reason) when is_atom(reason) do
    Atom.to_string(reason)
  end
end
