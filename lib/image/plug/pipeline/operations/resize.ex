defmodule Image.Plug.Pipeline.Operations.Resize do
  @moduledoc """
  Resize operation. Combines target dimensions, fit mode, gravity (focal
  point for cropping), upscale policy, and DPR (device pixel ratio).

  Either `:width`, `:height`, or both may be set. When only one is set,
  the other is inferred from the source aspect ratio per the chosen
  `:fit` mode.

  `:width` may also be the atom `:auto`, mirroring Cloudflare's
  client-hint-driven sizing. The interpreter resolves it to a concrete
  pixel count from request hints; if no hint is available it falls back
  to the source width.

  A side is in pixels, or `{:relative, fraction, rounding}`: that fraction
  of the same side of the image being resized, so `{:relative, 0.5,
  :nearest}` halves it and `{:relative, 1, :nearest}` keeps it. `:nearest`
  rounds once, after the density is applied. `:down` rounds down to whole
  pixels before that, as Cloudinary does. `{:ratio, number}` is that many
  times the other side, which may be relative. `:dpr` multiplies both sides and
  need not be whole.

  `largest?: true`, with no width, height or `:size_pct`, sizes the image
  as large as `:max_pixels` allows, with no side longer than its output
  format takes: down to that when the image is larger, and up to it
  only with `upscale?: true`. These are the IIIF `max` and `^max` sizes.

  A `:gravity` of `:face` crops to the largest face when `:image_vision`
  finds one. When it finds none, or is not loaded, `:face_fallback` takes
  its place, as each CDN does: the centre (the default), north for
  Cloudinary, or another gravity a URL names.

  `:outside` scales the image, keeping its aspect ratio, to the smallest
  size that covers the box, cropping nothing. `:extract` cuts the box
  out of the image without resizing it; a dimension it is not given
  follows the other by the aspect ratio of the image, and the box is the
  whole image when neither is given. A box that runs past an edge is cut
  short there. `:aspect_crop` crops to the box's aspect ratio and
  never enlarges: an image smaller than the box in either dimension
  gives the largest region of that aspect ratio, unscaled.

  `:scale_up` fits the image inside the box but never shrinks it: an
  image larger than the box in either dimension is unchanged.
  `:pad_scale_down` fits the image inside the box, never enlarging it,
  and pads it to the box. `:pad_unscaled` never scales: the image is
  centred on a canvas the size of the box, grown in each dimension the
  image is larger. `:pad_extract` never scales and its canvas is the
  box: a section is cut in each dimension the image is larger, placed by
  `:gravity`, and padding added in each it is smaller. A section placed by
  `{:crop_offset, x, y}` or `{:crop_center, x, y}` that runs past the right or
  bottom edge is cut short there, and padded. Given only one side,
  `:pad_extract` is `:contain`. `:pad` enlarges a smaller
  image before padding. `:pad_extend` fits the image inside the box,
  enlarging a smaller one, centres it (a half pixel rounding down and
  right) and fills the rest of the box by repeating its edge pixels.

  The padding of the four pad fits is `:background`: `nil` for white,
  `:transparent`, or a colour in any form `Image.Pixel.to_pixel/2`
  accepts. A colour with transparency adds an alpha band to an image
  that has none. With `:clear_padding?`, as on ImageKit, `nil` is
  transparent on an image that has an alpha band. With
  `:opaque_jpeg_padding?`, as on Cloudflare and imgix, a translucent colour is
  opaque in JPEG output. Without it, the `:matte` of
  `Image.Plug.Pipeline.Operations.Format` shows through.

  `:x_position` and `:y_position` place the image in the padding of the four pad fits, as
  `{align, offset}`, with the offset in pixels and possibly negative. An image
  moved past an edge of the box is clipped there. For `:extract` they place
  the box in the image instead, and the box is first made no larger than the
  image less the offset. On an axis left at the default, `{:center, 0}`, the
  box of `:extract`, and of a `:cover` or `:crop` placed by a compass
  `:gravity`, is placed by the gravity, with a spare pixel before it.

  * `{:start, offset}` is `offset` pixels in from the left or top edge.

  * `{:end, offset}` is `offset` pixels in from the right or bottom edge.

  * `{:center, offset}` is centred and then moved `offset` pixels right or
    down. A spare pixel of padding goes to the right or bottom. This is the
    default, with an offset of `0`.

  * `{:center_up, offset}` is the same, with the spare pixel at the left or
    top.

  * `{:center_down, offset}` is `{:center, offset}` kept as it is on an axis
    that the gravity would otherwise place, as imgix places the box of a crop
    across the image.

  An offset of `{:relative, fraction}` is that fraction of the same side of the
  image being resized. `place/2` sets both from `:gravity`, which says
  nothing by itself for a fit that pads without cutting.

  `:rounding` is how a side that follows from the aspect ratio becomes whole
  pixels: to the `:nearest`, or always `:down` or `:up`. For a `:cover` or
  `:crop` placed by a gravity it is the covered side of the box the image is
  scaled to before the box is cut from it.

  With `whole_pixels?: true`, as on Cloudinary, the box is worked out in whole
  pixels before the image is scaled to it. A fit within the box stretches the
  image to the rounded box rather than scaling both sides by one factor. With
  `box_rounding: :toward_source` too, the box of a fit within it is worked
  out on both sides, a missing side from the aspect ratio, and each side is
  rounded toward the image's own side: up when the image is reduced, down
  when it is enlarged. Cloudinary does this for `c_fit` and `c_limit` with a
  `dpr_` written as a decimal. A
  `:cover` or `:crop` given one side covers the box that side and the rounded
  other side make. One that reduces the image, placed by a compass gravity or a
  point, cuts the box's aspect ratio out of the image first: the cut side is
  rounded down to whole pixels and so is its offset, except that a point
  centres it, rounding half a pixel up. The cut is then scaled by the factor
  that makes the cut side its length in the box, the other side is rounded,
  and any pixel that leaves over is cut off at the gravity's side.

  With `:max_side`, a box with a side longer than that is scaled down, both
  sides by one factor, until that side fits; a missing side counts at the
  length the aspect ratio gives it. A `:contain` or `:scale_down` resize is
  then worked out in that box before it is rounded, and the other fits in
  the box rounded to whole pixels. imgix does this at 16384.

  A `:cover`, `:crop`, `:extract` or `:aspect_crop` resize places its
  crop by `:gravity`:

  * `{:xy, x, y}` — by the fraction of the slack in each axis, `0.0`
    keeping the left or top edge and `1.0` the right or bottom.

  * `{:focal, x, y}` — centred on a point given relative to the image,
    each coordinate in `0.0..1.0`.

  * `{:pixel, x, y}` — centred on a point in the pixels of the image
    being resized.

  * `{:crop_offset, x, y}` — with its top-left corner at a point in the
    pixels of the resized image, before cropping. For `:extract`, which
    does not resize, each coordinate may also be `{:relative, fraction}`
    of the image. A coordinate `{:center, c}` centres the box on `c` on
    that axis instead, as ImageKit's `xc-` and `yc-` do beside `x-` or `y-`.

  * `{:crop_center, x, y}` — centred on a point in the pixels of the
    resized image, before cropping. A centre may have a fraction.

  A centre is the corner half the box before it, rounded half up, and a corner before the
  image is at its edge. Every crop is clamped to the image, except that an
  `:extract` box that runs past the right or bottom edge is cut short there.

  """

  @type fit ::
          :contain
          | :cover
          | :crop
          | :pad
          | :scale_down
          | :squeeze
          | :outside
          | :extract
          | :aspect_crop
          | :scale_up
          | :pad_scale_down
          | :pad_unscaled
          | :pad_extract
          | :pad_extend

  @type gravity ::
          :auto
          | :face
          | :center
          | :north
          | :south
          | :east
          | :west
          | :north_east
          | :north_west
          | :south_east
          | :south_west
          | {:xy, float(), float()}
          | {:focal, float(), float()}
          | {:pixel, non_neg_integer(), non_neg_integer()}
          | {:crop_offset, offset(), offset()}
          | {:crop_center, number(), number()}

  @type offset :: non_neg_integer() | {:relative, number()} | {:center, number()}

  @type position ::
          {:start | :center | :center_up | :center_down | :end, integer() | {:relative, number()}}

  @type side ::
          number()
          | {:relative, fraction :: number(), :nearest | :down}
          | {:ratio, number()}

  @type t :: %__MODULE__{
          width: nil | :auto | side(),
          height: nil | side(),
          fit: fit(),
          gravity: gravity(),
          upscale?: boolean(),
          dpr: number(),
          face_zoom: float(),
          face_fallback: gravity(),
          size_pct: nil | number(),
          largest?: boolean(),
          background: nil | :transparent | String.t(),
          clear_padding?: boolean(),
          opaque_jpeg_padding?: boolean(),
          x_position: position(),
          y_position: position(),
          rounding: :nearest | :down | :up,
          whole_pixels?: boolean(),
          box_rounding: :nearest | :toward_source,
          max_side: nil | pos_integer()
        }

  defstruct width: nil,
            height: nil,
            fit: :contain,
            gravity: :center,
            upscale?: true,
            dpr: 1,
            face_zoom: 0.0,
            # The gravity used when no face is found.
            face_fallback: :center,
            # Percentage-of-source resize. When set (a positive number,
            # typically `0.0..100.0`), the interpreter resizes by this
            # percentage instead of using `width`/`height`. Mutually
            # exclusive with `width`/`height`; the IIIF Image API 3.0
            # `pct:N` size form maps to this field, and the URL builder
            # emits `pct:N` when `size_pct` is set and dimensions are
            # nil.
            size_pct: nil,
            # Sizes the image as large as `:max_pixels` and its output
            # format allow, which IIIF `max` and `^max` ask for.
            largest?: false,
            # The padding colour of the pad fits; `nil` is white.
            background: nil,
            clear_padding?: false,
            opaque_jpeg_padding?: false,
            # Where the pad fits put the image in the box.
            x_position: {:center, 0},
            y_position: {:center, 0},
            # How a side that follows from the aspect ratio becomes whole
            # pixels: Cloudflare rounds it down, imgix up for a padded image,
            # and the other CDNs to the nearest.
            rounding: :nearest,
            # Whether the box is worked out in whole pixels before the image
            # is scaled to it, as Cloudinary does.
            whole_pixels?: false,
            # How the sides of that box become whole pixels: to the nearest,
            # or toward the image's own side.
            box_rounding: :nearest,
            # The longest side the box may have; `nil` is no limit.
            max_side: nil

  @pad_fits [:pad, :pad_scale_down, :pad_unscaled, :pad_extract]

  @at_left [:west, :north_west, :south_west]
  @at_right [:east, :north_east, :south_east]
  @at_top [:north, :north_west, :north_east]
  @at_bottom [:south, :south_west, :south_east]

  @doc """
  Returns whether a resize pads the image to its box, so that its
  `:background` is drawn.

  ### Arguments

  * `resize` is an `Image.Plug.Pipeline.Operations.Resize`.

  ### Returns

  * `true` for the `:pad`, `:pad_scale_down`, `:pad_unscaled` and
    `:pad_extract` fits, or

  * `false` otherwise.

  ### Examples

      iex> Image.Plug.Pipeline.Operations.Resize.pad?(%Image.Plug.Pipeline.Operations.Resize{fit: :pad})
      true

      iex> Image.Plug.Pipeline.Operations.Resize.pad?(%Image.Plug.Pipeline.Operations.Resize{fit: :cover})
      false

  """
  @spec pad?(t()) :: boolean()
  def pad?(%__MODULE__{fit: fit}) do
    fit in @pad_fits
  end

  @doc """
  Sets the padding colour of a resize that pads, and leaves any other
  resize unchanged.

  ### Arguments

  * `resize` is an `Image.Plug.Pipeline.Operations.Resize`, or `nil`.

  * `background` is `nil` for white, `:transparent`, or a colour.

  ### Returns

  * The resize, with `:background` set when `pad?/1` is true, or

  * `nil` when `resize` is `nil`.

  ### Examples

      iex> resize = %Image.Plug.Pipeline.Operations.Resize{fit: :pad}
      iex> Image.Plug.Pipeline.Operations.Resize.put_background(resize, "red").background
      "red"

      iex> resize = %Image.Plug.Pipeline.Operations.Resize{fit: :cover}
      iex> Image.Plug.Pipeline.Operations.Resize.put_background(resize, "red").background
      nil

  """
  @spec put_background(t() | nil, nil | :transparent | String.t()) :: t() | nil
  def put_background(nil, _background) do
    nil
  end

  def put_background(%__MODULE__{} = resize, background) do
    if pad?(resize) do
      %{resize | background: background}
    else
      resize
    end
  end

  @doc """
  Places the image in its padding by the gravity of a resize that pads, or the
  box that an `:extract` resize cuts out of the image, and leaves any other
  resize unchanged.

  A compass gravity puts the image against the edges it names. On an axis it
  does not name, and for any other gravity, the image is centred. The gravity is
  kept as it was given.

  ### Arguments

  * `resize` is an `Image.Plug.Pipeline.Operations.Resize`.

  * `options` is a keyword list of options.

  ### Options

  * `:center` is `:center` or `:center_up`, for a spare pixel of padding after
    or before a centred image. The default is `:center`.

  * `:x` and `:y` move the image that many pixels in from the edge it is
    against, or right and down when it is centred. Each is an integer or
    `{:relative, fraction}`. The default is `0`.

  ### Returns

  * The resize, with `:x_position` and `:y_position` set when `pad?/1` is true or the
    fit is `:extract`.

  ### Examples

      iex> alias Image.Plug.Pipeline.Operations.Resize
      iex> resize = Resize.place(%Resize{fit: :pad, gravity: :north}, y: 10)
      iex> {resize.x_position, resize.y_position}
      {{:center, 0}, {:start, 10}}

      iex> alias Image.Plug.Pipeline.Operations.Resize
      iex> resize = Resize.place(%Resize{fit: :cover, gravity: :north})
      iex> {resize.gravity, resize.y_position}
      {:north, {:center, 0}}

  """
  @spec place(t(), Keyword.t()) :: t()
  def place(%__MODULE__{gravity: gravity} = resize, options \\ []) do
    if pad?(resize) or resize.fit == :extract do
      center = Keyword.get(options, :center, :center)
      x = {alignment(gravity, @at_left, @at_right, center), Keyword.get(options, :x, 0)}
      y = {alignment(gravity, @at_top, @at_bottom, center), Keyword.get(options, :y, 0)}

      %{resize | x_position: x, y_position: y}
    else
      resize
    end
  end

  @doc """
  Returns where an `:extract` resize, or a `:cover` or `:crop` placed by a
  compass gravity, places its box on an axis.

  ### Arguments

  * `resize` is an `Image.Plug.Pipeline.Operations.Resize`.

  * `axis` is `:x` or `:y`.

  ### Returns

  * `{align, offset}`: the `:x_position` or `:y_position` of the resize, or, when it is
    the default `{:center, 0}`, the alignment of a compass `:gravity` on that
    axis with an offset of `0`. A centred box has the spare pixel before it.

  ### Examples

      iex> alias Image.Plug.Pipeline.Operations.Resize
      iex> Resize.extract_position(%Resize{fit: :extract, gravity: :south_east}, :y)
      {:end, 0}

      iex> alias Image.Plug.Pipeline.Operations.Resize
      iex> Resize.extract_position(%Resize{fit: :extract, x_position: {:start, -10}}, :x)
      {:start, -10}

  """
  @spec extract_position(t(), :x | :y) :: position()
  def extract_position(%__MODULE__{x_position: {:center, 0}, gravity: gravity}, :x) do
    {alignment(gravity, @at_left, @at_right, :center_up), 0}
  end

  def extract_position(%__MODULE__{x_position: position}, :x) do
    position
  end

  def extract_position(%__MODULE__{y_position: {:center, 0}, gravity: gravity}, :y) do
    {alignment(gravity, @at_top, @at_bottom, :center_up), 0}
  end

  def extract_position(%__MODULE__{y_position: position}, :y) do
    position
  end

  defp alignment(gravity, at_start, at_end, center) do
    cond do
      gravity in at_start -> :start
      gravity in at_end -> :end
      true -> center
    end
  end
end
