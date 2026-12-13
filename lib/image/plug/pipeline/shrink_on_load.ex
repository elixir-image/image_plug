defmodule Image.Plug.Pipeline.ShrinkOnLoad do
  @moduledoc """
  Decides whether a source may be decoded at a fraction of its size.

  libvips decodes a JPEG at 1/2, 1/4 or 1/8 of its size, and a WebP at
  any size, far faster and in far less memory than the whole image. When
  a pipeline starts by scaling the whole image down, the source is opened
  that way: `shrink_function/1` gives the function `Image.open/2` calls
  with the header, and the interpreter then scales the shrunk image to the
  exact size it would have scaled the whole one to (see the `:source_size`
  option of `Image.Plug.Pipeline.Interpreter.execute/3`), so the output
  has the same size, and differs only as libvips `thumbnail` differs from
  a resize of the whole image. ImageKit is libvips `thumbnail` itself.

  A pipeline qualifies when its first operation, after any
  `Operations.Orientation`, and any `Operations.Background` when the
  source is opaque, is an `Operations.Resize` that fits the whole
  image in its box (`:contain`, `:scale_down`, `:squeeze` and the pad
  fits, or `:cover` and `:crop` given one side), or that covers the box
  and cuts it out at a compass gravity or a point relative to the image
  (`:cover` and `:crop` given both sides), without faces or saliency.
  Cloudflare decodes a WebP whole, as its live CDN does.

  """

  alias Image.Plug.Pipeline
  alias Image.Plug.Pipeline.{Frames, Interpreter, Operations}
  alias Image.Plug.Provider

  # The fits that scale the whole image, with any padding added after.
  @whole_image_fits [:contain, :scale_down, :squeeze, :pad, :pad_scale_down, :pad_extend]

  # The gravities that place a cut at an edge, a corner or the middle.
  @compass_gravities [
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

  # The providers whose live CDNs shrink on load (ImageKit, measured as
  # exact; Cloudflare, closer than a whole decode for a JPEG) or that differ
  # from it about as much as from a whole decode (Cloudinary and imgix),
  # measured on 2026-12-13. The IIIF Image API defines the size of the
  # result and not how it is resampled, and its servers decode at a scale.
  @providers [
    Provider.ImageKit,
    Provider.Cloudinary,
    Provider.Imgix,
    Provider.Cloudflare,
    Provider.IIIF
  ]

  # The providers whose live CDNs decode a WebP whole: shrunk, it moves
  # away from them (Cloudflare, measured on 2026-12-13).
  @whole_webp [Provider.Cloudflare]

  @doc """
  Returns the function to give `Image.open/2` as its `:shrink` option, or
  `nil` when the pipeline must see the whole source.

  ### Arguments

  * `pipeline` is a normalised `t:Image.Plug.Pipeline.t/0`.

  ### Returns

  * a function of the header image that returns the factor by which the
    pipeline reduces it, `1` when it does not, or

  * `nil` when the pipeline does not start by scaling the whole image.

  ### Example

      iex> alias Image.Plug.Pipeline
      iex> resize = %Pipeline.Operations.Resize{width: 100}
      iex> pipeline = %{Pipeline.append(Pipeline.new(), resize) | provider: Image.Plug.Provider.ImageKit}
      iex> shrink = Pipeline.ShrinkOnLoad.shrink_function(pipeline)
      iex> shrink.(Image.new!(800, 400))
      8.0

  """
  @spec shrink_function(Pipeline.t()) :: (Vix.Vips.Image.t() -> number()) | nil
  def shrink_function(%Pipeline{provider: provider} = pipeline) when provider in @providers do
    {orientation, operations} = leading_orientation(pipeline.operations)
    {backgrounds, operations} = leading_backgrounds(operations)

    case operations do
      [%Operations.Resize{} = resize | _rest] ->
        resize_shrink(resize, orientation, backgrounds, provider in @whole_webp)

      _other ->
        nil
    end
  end

  def shrink_function(_pipeline) do
    nil
  end

  @doc """
  Returns the size of an image once it is turned upright.

  ### Arguments

  * `size` is `{width, height}` as stored, or `nil`.

  * `orientation` is the EXIF orientation the image is turned by, `1`
    to `8`, or `nil`.

  ### Returns

  * `{width, height}` upright, which swaps the sides for orientations
    5 to 8, or

  * `nil` when `size` is `nil`.

  ### Examples

      iex> Image.Plug.Pipeline.ShrinkOnLoad.upright_size({600, 400}, 6)
      {400, 600}

      iex> Image.Plug.Pipeline.ShrinkOnLoad.upright_size({600, 400}, nil)
      {600, 400}

  """
  @spec upright_size({pos_integer(), pos_integer()} | nil, integer() | nil) ::
          {pos_integer(), pos_integer()} | nil
  def upright_size({width, height}, orientation) when orientation in 5..8 do
    {height, width}
  end

  def upright_size(size, _orientation) do
    size
  end

  # A resize the source may be shrunk for, and the function that finds by
  # how much from the header.
  defp resize_shrink(resize, orientation, backgrounds, whole_webp?) do
    if whole_image?(resize) do
      fn header ->
        if whole_webp? and webp?(header) do
          1
        else
          header_factor(resize, orientation, backgrounds, header)
        end
      end
    end
  end

  defp webp?(header) do
    case Vix.Vips.Image.header_value(header, "vips-loader") do
      {:ok, "webpload" <> _form} -> true
      _other -> false
    end
  end

  defp whole_image?(%Operations.Resize{gravity: gravity, largest?: largest?})
       when gravity in [:auto, :face] or largest? do
    false
  end

  defp whole_image?(%Operations.Resize{fit: fit}) when fit in @whole_image_fits do
    true
  end

  # A cover or a crop with one side has nothing to crop, and scales the
  # whole image, unless it cuts whole pixels out first.
  defp whole_image?(%Operations.Resize{fit: fit, width: width, height: height} = resize)
       when fit in [:cover, :crop] and is_nil(width) != is_nil(height) do
    not resize.whole_pixels?
  end

  # One with both sides scales the whole image to cover the box, and cuts the
  # box from it at a place that is a fraction of the image, so the cut is the
  # same on the shrunk image scaled to the same size.
  defp whole_image?(%Operations.Resize{fit: fit} = resize) when fit in [:cover, :crop] do
    not resize.whole_pixels? and relative_place?(resize.gravity) and
      unmoved?(resize.x_position) and unmoved?(resize.y_position)
  end

  defp whole_image?(_resize) do
    false
  end

  defp relative_place?(gravity) when gravity in @compass_gravities do
    true
  end

  defp relative_place?({form, _x, _y}) when form in [:xy, :focal] do
    true
  end

  defp relative_place?(_gravity) do
    false
  end

  defp unmoved?({_align, 0}) do
    true
  end

  defp unmoved?(_position) do
    false
  end

  defp leading_orientation([%Operations.Orientation{value: value} | rest]) do
    {value, rest}
  end

  defp leading_orientation(operations) do
    {nil, operations}
  end

  # A background before the resize fills the transparent parts of the
  # image, so it changes nothing in an opaque one, and the image may be
  # shrunk before it as well as after.
  defp leading_backgrounds(operations) do
    Enum.split_while(operations, &match?(%Operations.Background{}, &1))
  end

  # How much smaller than the source the pipeline scales it. A pipeline that
  # enlarges or keeps the size reduces by 1. An animation is never shrunk:
  # each frame is resized as an image of its own. The factor of a uniform
  # scale is that of the side the box binds, which is the larger ratio, as
  # libvips `thumbnail` takes it.
  defp header_factor(resize, orientation, backgrounds, header) do
    if Frames.animated?(header) or filled?(backgrounds, header) do
      1
    else
      orientation = orientation || header_orientation(header)
      size = upright_size({Image.width(header), Image.height(header)}, orientation)
      size_factor(Interpreter.scaled_size(resize, size), size, resize.fit)
    end
  end

  defp filled?([], _header) do
    false
  end

  defp filled?([_ | _], header) do
    Image.has_alpha?(header)
  end

  # A squeeze scales the sides by different factors, and is shrunk only by
  # the smaller, so that neither side is enlarged after the decode.
  defp size_factor({:ok, {scaled_width, scaled_height}}, {width, height}, :squeeze) do
    max(min(width / scaled_width, height / scaled_height), 1)
  end

  defp size_factor({:ok, {scaled_width, scaled_height}}, {width, height}, _fit) do
    max(max(width / scaled_width, height / scaled_height), 1)
  end

  defp size_factor(:error, _size, _fit) do
    1
  end

  defp header_orientation(header) do
    case Vix.Vips.Image.header_value(header, "orientation") do
      {:ok, orientation} -> orientation
      _untagged -> nil
    end
  end
end
