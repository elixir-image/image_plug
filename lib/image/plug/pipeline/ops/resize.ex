defmodule Image.Plug.Pipeline.Ops.Resize do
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

  `:outside` scales the image, keeping its aspect ratio, to the smallest
  size that covers the box, cropping nothing. `:extract` cuts the box
  out of the image without resizing it; a dimension it is not given is
  the image's own. `:aspect_crop` crops to the box's aspect ratio and
  never enlarges: an image smaller than the box in either dimension
  gives the largest region of that aspect ratio, unscaled.

  `:scale_up` fits the image inside the box but never shrinks it: an
  image larger than the box in either dimension is unchanged.
  `:pad_scale_down` fits the image inside the box, never enlarging it,
  and pads it to the box. `:pad_unscaled` never scales: the image is
  centred on a canvas the size of the box, grown in each dimension the
  image is larger. `:pad_extract` never scales and its canvas is the
  box: a centred section is cut in each dimension the image is larger,
  and padding added in each it is smaller. `:pad` enlarges a smaller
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
  `Image.Plug.Pipeline.Ops.Format` shows through.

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
    of the image.

  * `{:crop_center, x, y}` — centred on a point in the pixels of the
    resized image, before cropping.

  Every crop is clamped to the image.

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
          | {:crop_center, non_neg_integer(), non_neg_integer()}

  @type offset :: non_neg_integer() | {:relative, number()}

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
          size_pct: nil | number(),
          background: nil | :transparent | String.t(),
          clear_padding?: boolean(),
          opaque_jpeg_padding?: boolean(),
          rounding: :nearest | :down
        }

  defstruct width: nil,
            height: nil,
            fit: :contain,
            gravity: :center,
            upscale?: true,
            dpr: 1,
            face_zoom: 0.0,
            # Percentage-of-source resize. When set (a positive number,
            # typically `0.0..100.0`), the interpreter resizes by this
            # percentage instead of using `width`/`height`. Mutually
            # exclusive with `width`/`height`; the IIIF Image API 3.0
            # `pct:N` size form maps to this field, and the URL builder
            # emits `pct:N` when `size_pct` is set and dimensions are
            # nil.
            size_pct: nil,
            # The padding colour of the pad fits; `nil` is white.
            background: nil,
            clear_padding?: false,
            opaque_jpeg_padding?: false,
            # How a side that follows from the aspect ratio becomes whole
            # pixels: Cloudflare rounds it down, the other CDNs to the nearest.
            rounding: :nearest

  @pad_fits [:pad, :pad_scale_down, :pad_unscaled, :pad_extract]

  @doc """
  Returns whether a resize pads the image to its box, so that its
  `:background` is drawn.

  ### Arguments

  * `resize` is an `Image.Plug.Pipeline.Ops.Resize`.

  ### Returns

  * `true` for the `:pad`, `:pad_scale_down`, `:pad_unscaled` and
    `:pad_extract` fits, or

  * `false` otherwise.

  ### Examples

      iex> Image.Plug.Pipeline.Ops.Resize.pad?(%Image.Plug.Pipeline.Ops.Resize{fit: :pad})
      true

      iex> Image.Plug.Pipeline.Ops.Resize.pad?(%Image.Plug.Pipeline.Ops.Resize{fit: :cover})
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

  * `resize` is an `Image.Plug.Pipeline.Ops.Resize`, or `nil`.

  * `background` is `nil` for white, `:transparent`, or a colour.

  ### Returns

  * The resize, with `:background` set when `pad?/1` is true, or

  * `nil` when `resize` is `nil`.

  ### Examples

      iex> resize = %Image.Plug.Pipeline.Ops.Resize{fit: :pad}
      iex> Image.Plug.Pipeline.Ops.Resize.put_background(resize, "red").background
      "red"

      iex> resize = %Image.Plug.Pipeline.Ops.Resize{fit: :cover}
      iex> Image.Plug.Pipeline.Ops.Resize.put_background(resize, "red").background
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
end
