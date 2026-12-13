defmodule Image.Plug.Pipeline.Operations.Background do
  @moduledoc """
  Background fill operation. Puts a solid colour behind whatever is
  transparent in the working image.

  The colour is parsed lazily by the interpreter — accepted forms are
  `#rgb`, `#rrggbb`, `#rrggbbaa`, CSS colour names, and `rgb()` /
  `rgba()` functional notation. An opaque colour leaves an opaque image, and
  a translucent one leaves the image as translucent as the colour.

  * `:order` is when the colour is filled in: `:before_effects`, or `:last`,
    behind everything the other operations left transparent, such as rounded
    corners and a translucent border.

  * `:jpeg` is what becomes of a translucent colour in JPEG output, which has
    no transparency. `:blend` lays the result over the `:matte` of
    `Image.Plug.Pipeline.Operations.Format`, as ImageKit does. `:opaque` fills with
    the opaque colour, as Cloudflare does. `:drop_opacity` fills with the
    translucent colour and then ignores the opacity of the result, as imgix and
    Cloudinary do.

  * `:opaque_fill` is `nil`, or the colour that, when the image its stage
    started from has no alpha band, fills only the pixels the other operations left wholly
    transparent, in place of laying `:color` behind the image. Translucent
    pixels, such as a translucent border, are left as they are. ImageKit
    composes `bg-` behind an image with transparency, and colours each part
    it adds to an opaque one itself.

  """

  @type t :: %__MODULE__{
          color: String.t(),
          order: :before_effects | :last,
          jpeg: :blend | :opaque | :drop_opacity,
          opaque_fill: nil | String.t()
        }

  @enforce_keys [:color]
  defstruct [:color, order: :before_effects, jpeg: :blend, opaque_fill: nil]
end
