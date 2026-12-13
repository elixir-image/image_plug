defmodule Image.Plug.Pipeline.Operations.Draw.Layer do
  @moduledoc """
  A single overlay layer used by `Image.Plug.Pipeline.Operations.Draw`.

  The interpreter skips a layer when the base is smaller than
  `:min_base`. Otherwise it loads the layer source through the source
  resolver (an SVG overlay is decoded only if the resolver's
  `:allowed_formats` admits SVG) and then, in order:

  * runs `:operations` on it, a pipeline of its own that may hold a `Draw` with
    more layers.

  * sizes it to `:width` × `:height` by the main image's `:fit` and
    `:gravity` rules, with `:pad` padding transparently.

  * rotates it clockwise by `:rotate` degrees, any angle, with
    transparent corners.

  * fills its transparent pixels, padding included, with `:background`.

  * multiplies its alpha by `:opacity`.

  * tiles it by `:repeat`: `true` over the whole base from its top-left
    corner, `:x` as a row at its vertical position, `:y` as a column at
    its horizontal position, and `:grid` as imgix's `mark-tile=grid`
    lays it out: `:margin` apart, columns starting `:margin` left of the
    base, rows ending flush with its bottom, and clipped to the base less
    `:margin` at its right and top.

  * composites it at its position, keeping the base's bands. A part
    outside the base is clipped.

  Position is either `nil` (centre) or `{:offset, ...}` with any
  combination of `:top` / `:bottom` and `:left` / `:right` (a side and
  its opposite cannot both be set; the provider rejects that at parse
  time). An axis with no side is centred. `:left` and `:top` place the
  layer's `:anchor` point, which defaults to its top-left corner, and
  may be negative; `:right` and `:bottom` are the distance from the
  base's edge to the layer's.

  Position may also be `{:inside, across, down}`, which keeps the layer
  inside the base. Each axis is `:center`, or `{base, layer, pixels}`: the
  point `layer` of the way along the layer is put `pixels` from the point
  `base` of the way along the base, as `{1.0, 1.0, -10}` is 10 pixels from
  the far edge.

  A length is pixels or `{:fraction, f}`, a fraction of the base's
  width for a horizontal length and of its height for a vertical one.
  `:width` and `:height` may also be `{:fraction, f, margins}`: a
  fraction of the base's dimension less `margins` (0, 1 or 2) times the
  `:margin`.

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
  @type repeat :: false | true | :x | :y | :grid
  @type length :: integer() | {:fraction, float()}
  @type size :: nil | pos_integer() | {:fraction, float(), 0..2}
  @type axis :: :center | {base :: float(), layer :: float(), pixels :: integer()}
  @type position ::
          nil
          | {:offset, [{:top | :bottom | :left | :right, length()}]}
          | {:inside, axis(), axis()}

  @type t :: %__MODULE__{
          source: Image.Plug.Source.t(),
          operations: [Image.Plug.Pipeline.operation()],
          width: size(),
          height: size(),
          fit: fit(),
          gravity: Image.Plug.Pipeline.Operations.Resize.gravity(),
          opacity: float(),
          repeat: repeat(),
          position: position(),
          background: nil | String.t(),
          rotate: number(),
          margin: non_neg_integer() | {:fraction, float()},
          anchor: {float(), float()},
          min_base: {non_neg_integer(), non_neg_integer()}
        }

  @enforce_keys [:source]
  defstruct source: nil,
            # The operations run on the layer before it is sized.
            operations: [],
            width: nil,
            height: nil,
            fit: :contain,
            gravity: :center,
            opacity: 1.0,
            repeat: false,
            position: nil,
            background: nil,
            rotate: 0,
            # The space between the layer and the base's edges, and
            # between `:grid` tiles.
            margin: 0,
            # The point of the layer a `:left` / `:top` offset places.
            anchor: {0.0, 0.0},
            # The smallest base the layer is drawn on.
            min_base: {0, 0}
end
