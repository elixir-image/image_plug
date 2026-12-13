defmodule Image.Plug.Pipeline.Operations.Rotate do
  @moduledoc """
  Rotation operation. Rotates the working image by `angle` degrees
  clockwise.

  Any angle is accepted by the IR and the interpreter. A multiple of
  90° is a lossless quarter turn; any other angle enlarges the canvas
  to hold the rotated image and leaves its corners transparent.
  `:jpeg_corners` is the colour they have instead in JPEG output, or
  `nil` for the `:matte` of `Image.Plug.Pipeline.Operations.Format`, which
  every other transparent pixel takes. `:opaque_corners` is the colour the
  corners of an image without transparency have in any output, as with
  Cloudinary's `b_`.

  With `zoom: true` the rotated image is instead cropped to the largest
  centred rectangle of the original's aspect ratio that it fills, and
  scaled back to the original size, so no corner is exposed and the
  frame keeps its shape. This is imgix's `rot`.

  `before_resize: true` rotates before the pipeline's resize, so the
  resize's width and height refer to the rotated image. Cloudflare
  documents this order, and Cloudinary and ImageKit rotate first within
  a transform stage. By default (IIIF's region → size → rotation
  order, and imgix) the image is resized first. imgix pads an image after
  turning it, so there it is `true` for a fit that pads or extends.

  Provider URL parsers map their CDN's grammar onto it:

  * **Cloudinary** `a_` and **ImageKit** `rt` take any angle, clockwise
    (ImageKit writes a counter-clockwise angle as `rt-N<degrees>`).

  * **imgix** `rot` takes any angle counter-clockwise, with `zoom: true`.

  * **Cloudflare** documents quarter turns only.

  * **IIIF Image API 3.0** accepts arbitrary `0..360` (integer or
    fractional).

  An angle of `0` (or `+0.0`) is a no-operation and is dropped by
  `Image.Plug.Pipeline.Normaliser`.

  """

  @type t :: %__MODULE__{
          angle: number(),
          zoom: boolean(),
          before_resize: boolean(),
          jpeg_corners: nil | String.t(),
          opaque_corners: nil | String.t()
        }

  defstruct angle: 0,
            zoom: false,
            before_resize: false,
            jpeg_corners: nil,
            opaque_corners: nil

  @doc """
  Normalises an angle in degrees to the range `0` up to (not including)
  `360`, keeping an integer angle an integer.

  ### Arguments

  * `angle` is the angle in degrees, positive or negative.

  ### Returns

  * The equivalent angle in `0..359` for an integer, or in `0.0` up to
    `360.0` for a float.

  ### Examples

      iex> Image.Plug.Pipeline.Operations.Rotate.normalise_angle(-90)
      270

      iex> Image.Plug.Pipeline.Operations.Rotate.normalise_angle(405.5)
      45.5

  """
  @spec normalise_angle(number()) :: number()
  def normalise_angle(angle) when is_integer(angle) do
    Integer.mod(angle, 360)
  end

  def normalise_angle(angle) when is_float(angle) do
    normalised = angle - 360.0 * Float.floor(angle / 360.0)

    if normalised >= 360.0 do
      0.0
    else
      normalised
    end
  end
end
