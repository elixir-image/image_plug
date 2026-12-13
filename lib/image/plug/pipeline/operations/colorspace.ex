defmodule Image.Plug.Pipeline.Operations.Colorspace do
  @moduledoc """
  Convert the image to a different colorspace.

  Wraps `Image.to_colorspace/2`. Covers two CDN-grammar features
  with one IR primitive:

  * **Monochrome** — `target: :bw` produces a true 1-channel
    grayscale image (smaller bytes than `Adjust{saturation: 0.0}`).
    No provider parser produces it today: imgix's `monochrome=<hex>`
    maps to `Image.Plug.Pipeline.Operations.Tint`.

  * **Colorspace conversion** — any other target. Used by imgix's
    `cs=<space>` and Cloudinary's `cs_<space>`. Common values
    include `:srgb`, `:cmyk`, `:rgb`, `:lab`, `:hsv`. See
    `Image.Interpretation.known_interpretations/0` for the full
    list `Image.to_colorspace/2` accepts.

  * **Colour profile conversion** — `:adobe_rgb` or `:apple_rgb`
    converts with `Image.to_colorspace/3` to an ICC profile that
    `image` ships, and embeds it. Used by imgix's `cs=adobergb1998`
    and `cs=rgb`.

  ### Pipeline ordering

  The `Image.Plug.Pipeline.Normaliser` slots `Colorspace` between
  `Adjust` (which expects RGB) and `ReplaceColor` (whose colour
  matching operates on the post-conversion bytes). When you don't
  use `Adjust` or `ReplaceColor`, the relative order doesn't matter.

  """

  @type t :: %__MODULE__{
          target: atom()
        }

  defstruct target: :srgb
end
