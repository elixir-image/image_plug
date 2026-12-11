defmodule Image.Plug.Pipeline.Ops.Draw.Layer do
  @moduledoc """
  A single overlay layer used by `Image.Plug.Pipeline.Ops.Draw`.

  The interpreter loads the layer source through the source resolver
  (an SVG overlay is decoded only if the resolver's `:allowed_formats`
  admits SVG) and then, in order:

  * sizes it to `:width` × `:height` by the main image's `:fit` and
    `:gravity` rules, with `:pad` padding transparently.

  * rotates it by `:rotate`.

  * fills its transparent pixels, padding included, with `:background`.

  * multiplies its alpha by `:opacity`.

  * tiles it by `:repeat`: `true` over the whole base from its top-left
    corner, `:x` as a row at its vertical position, `:y` as a column at
    its horizontal position.

  * composites it at its position, keeping the base's bands.

  Position is either `nil` (centre) or `{:offset, ...}` with any
  combination of `:top` / `:bottom` and `:left` / `:right` (a side and
  its opposite cannot both be set; the provider rejects that at parse
  time).

  """

  @type fit ::
          :contain
          | :cover
          | :crop
          | :pad
          | :pad_scale_down
          | :scale_down
          | :scale_up
          | :squeeze
          | :aspect_crop
  @type repeat :: false | true | :x | :y
  @type position :: nil | {:offset, keyword()}

  @type t :: %__MODULE__{
          source: Image.Plug.Source.t(),
          width: nil | pos_integer(),
          height: nil | pos_integer(),
          fit: fit(),
          gravity: Image.Plug.Pipeline.Ops.Resize.gravity(),
          opacity: float(),
          repeat: repeat(),
          position: position(),
          background: nil | String.t(),
          rotate: 0 | 90 | 180 | 270
        }

  @enforce_keys [:source]
  defstruct source: nil,
            width: nil,
            height: nil,
            fit: :contain,
            gravity: :center,
            opacity: 1.0,
            repeat: false,
            position: nil,
            background: nil,
            rotate: 0
end
