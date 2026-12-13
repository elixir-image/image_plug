defmodule Image.Plug.Pipeline.Operations.ReplaceColor do
  @moduledoc """
  Replace one colour in the image with another, with a tolerance.

  `:method` is how:

  * **`:paint`** — `Image.replace_color/2` paints every matched pixel in the
    one colour `:to`. This is the default.

  * **`:shift`** — `Image.shift_color/2` moves every pixel near `:from` by the
    difference between `:from` and `:to`, so its shading is kept, as
    Cloudinary does. In the `a` and `b` of Lab, a pixel moves less the further
    it is from `:from`, and not at all from a distance of
    `sqrt(threshold * chroma)`, where `chroma` is that of `:from`. So a grey
    `:from` changes only pixels that are exactly grey. `:from` of `:auto` is the
    most prominent colour of the image (see
    `Image.Plug.Pipeline.ProminentColor`). The image is converted to sRGB
    first, and the other fields do not apply.

  `:paint` has two source-colour selection modes:

  * **Threshold** — pick all pixels within `:threshold` of `:from`.
    `:from` may be a hex string (`"#ff0000"`), a CSS-name string
    (`"misty_rose"` or `"misty rose"`), an integer in 0..255, an
    RGB three-tuple, or the atom `:auto` (the average of the
    top-left 10×10 region of the image is used; this is `Image`'s
    documented default).

  * **Range** — pick all pixels with channel values between
    `:less_than` and `:greater_than`. When both are set, range mode
    wins over the threshold mode.

  In both, matched pixels are replaced with `:to` (defaults to
  `"#000000"`). When `:blend?` is `true`, the replacement blends
  smoothly across the boundary rather than hard-cutting.

  """

  @type color :: String.t() | atom() | non_neg_integer() | [non_neg_integer()]

  @type t :: %__MODULE__{
          method: :paint | :shift,
          to: color(),
          from: color() | :auto,
          threshold: number(),
          less_than: nil | color(),
          greater_than: nil | color(),
          blend?: boolean()
        }

  defstruct method: :paint,
            to: "#000000",
            from: :auto,
            threshold: 20,
            less_than: nil,
            greater_than: nil,
            blend?: false
end
