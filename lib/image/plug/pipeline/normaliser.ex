defmodule Image.Plug.Pipeline.Normaliser do
  @moduledoc """
  Reorders, folds, and validates a pipeline so that two requests with
  the same semantic effect produce identical fingerprints — and so
  that order-sensitive libvips operations land in a position where
  they actually work.

  ### Stages

  A chained transformation is a list of stages separated by
  `Image.Plug.Pipeline.Ops.Stage` boundaries, each applied to the
  result of the one before. Every rule below applies to each stage on
  its own: no op moves across a boundary, and the cardinality limits
  are per stage. A stage left empty is dropped with its boundary.

  ### Canonical operation order

  Mirrors the order
  [Sharp](https://github.com/lovell/sharp/blob/main/src/pipeline.cc)
  applies operations internally (Sharp wraps the same libvips
  primitives this library uses). The order encodes years of
  experience with libvips' constraints — most importantly that
  resize must run early enough to benefit from libvips'
  shrink-on-load fast path, and that operations like blur, sharpen,
  and modulate must run in a specific bracket around resize.

  The ordering this module enforces:

  1. `%Trim{}` — trim has to run before resize so the resize sees
     only the meaningful pixels.

  2. `%Background{}` — flatten alpha against the chosen background
     before any colour-shifting op runs. With `order: :last` it runs
     instead after every other op, as Cloudinary does.

  3. `%Resize{}` — runs as early as possible so libvips can
     shrink-on-load.

  4. `%Rotate{}` and then `%Flip{}`. A rotation or flip with
     `before_resize: true` runs instead just before `%Resize{}`, flip
     first, which is the order Cloudflare documents.

  5. `%Border{}` — embedded after resize because it grows the canvas.
     With `order: :after_effects` it runs instead just before `%Draw{}`,
     as imgix does, and with `order: :last` after every other op, as
     Cloudinary does.

  6. `%Adjust{}` — Sharp's "modulate" stage. Runs after geometry
     so the new pixels participate in tone shifts, and after
     `%Enhance{}`. With the method `:display_p3`, that of imgix, `%Adjust{}`,
     `%Tint{}` and `%Sepia{}` become one `%Adjust{}`.

  7. `%Colorspace{}` — runs after `%Adjust{}` (whose multipliers
     expect RGB) and before `%ReplaceColor{}` (whose chroma-key
     match operates on the post-conversion bytes).

  8. `%ReplaceColor{}` — colour-substitution. Runs after Adjust so
     tone shifts on the source colour have already settled, and
     before the sigma-based ops so blur/sharpen operate on the
     post-replace pixels.

  9. `%Blur{}` — Sharp explicitly runs blur before sharpen.

  10. `%Sharpen{}`.

  11. `%Draw{}` — composite layers go on top of the finished base.

  12. `%Pipeline.Ops.Segment{}` — placeholder; ordered last for now.

  ### Cardinality

  These ops must appear at most once per stage. The provider's
  options parser already de-duplicates per request, but the
  normaliser is the source of truth so any future programmatic
  pipeline-builder gets the same guarantee:

  * `Resize`, `Trim`, `Flip`, `Rotate`, `Background`, `Border`,
    `Adjust`, `Colorspace`, `ReplaceColor`, `Sharpen`, `Blur`,
    `Segment`.

  `Draw` may appear at most once but holds an arbitrary list of
  layers internally, so multiple overlay requests collapse onto
  layers of one Draw op. The ops of a layer are normalised by the same
  rules.

  ### No-op folding

  Drops ops whose fields make them semantically inert:

  * `%Resize{width: nil, height: nil}`.

  * `%Rotate{angle: 0}`.

  * `%Flip{direction: nil}`.

  * `%Adjust{}` with every multiplier `1.0`.

  * `%Sharpen{sigma: 0}`, `%Sharpen{method: :unsharp_mask, amount: 0}`,
    `%Blur{sigma: 0}`.

  * `%Sepia{strength: 0}`, except with the method `:threshold`, and
    `%Tint{method: :display_p3, strength: 0}`.

  * `%Border{}` with every side `0`.

  * `%Trim{mode: :explicit}` with every side `0`.

  ### Idempotence

  `normalise(normalise(p)) == normalise(p)` for every input.

  ### Errors

  Returns `{:error, %Image.Plug.Error{tag: :invalid_option}}` when
  the pipeline contains more than one of an op kind that must be
  unique.

  """

  alias Image.Plug.{Error, Pipeline}
  alias Image.Plug.Pipeline.Ops

  # The canonical position of each op kind. Lower = earlier in the
  # pipeline. The interpreter is a straight reduce; this list is the
  # only place that knows about ordering.
  @order [
    # Metadata override comes first — `Image.set_orientation/2`
    # only mutates the EXIF tag and doesn't touch pixels, so its
    # position relative to other ops is irrelevant; placing it
    # first keeps the pipeline trace readable.
    {Ops.Orientation, 5},
    {Ops.Trim, 10},
    {Ops.Background, 20},
    # Crop is an absolute extract of a sub-rectangle and runs
    # before Resize so the IIIF spec order
    # `region → size → rotation → quality → format` is preserved
    # on round-trips through the IIIF provider.
    {Ops.Crop, 25},
    {Ops.Resize, 30},
    {Ops.Rotate, 40},
    {Ops.Flip, 50},
    {Ops.Border, 60},
    # Enhance normalises the image as a whole, so the adjustments
    # asked for by name apply on top of it, as on imgix.
    {Ops.Enhance, 69},
    {Ops.Adjust, 70},
    {Ops.Equalize, 71},
    {Ops.Colorspace, 72},
    # Profile-driven colourspace conversion runs alongside the
    # named-mode Colorspace op (`:srgb` etc).
    {Ops.IccTransform, 72},
    # Single-pass colour transforms after Adjust/Colorspace.
    {Ops.Sepia, 73},
    {Ops.Tint, 74},
    {Ops.ReplaceColor, 75},
    # Pixel-domain effects.
    {Ops.Posterize, 76},
    {Ops.Pixelate, 77},
    {Ops.PixelateFaces, 78},
    {Ops.Blur, 80},
    {Ops.Sharpen, 90},
    {Ops.Draw, 100},
    {Ops.Segment, 110},
    # Mask / silhouette / alpha adjustments come at the end so
    # they see the fully-rendered colour image.
    {Ops.Vignette, 195},
    {Ops.Fade, 200},
    {Ops.Rounded, 210},
    {Ops.DropShadow, 220},
    {Ops.Opacity, 230}
  ]

  @order_map Map.new(@order)

  # Op kinds that must appear at most once per pipeline.
  @single_instance_ops [
    Ops.Orientation,
    Ops.Trim,
    Ops.Background,
    Ops.Resize,
    Ops.Rotate,
    Ops.Flip,
    Ops.Border,
    Ops.Adjust,
    Ops.Enhance,
    Ops.Equalize,
    Ops.Colorspace,
    Ops.IccTransform,
    Ops.Sepia,
    Ops.Tint,
    Ops.ReplaceColor,
    Ops.Posterize,
    Ops.Pixelate,
    Ops.PixelateFaces,
    Ops.Blur,
    Ops.Sharpen,
    Ops.Draw,
    Ops.Segment,
    Ops.Vignette,
    Ops.Fade,
    Ops.Rounded,
    Ops.DropShadow,
    Ops.Opacity
  ]

  @doc """
  Normalises a pipeline. See the moduledoc for the rules applied.

  ### Arguments

  * `pipeline` is an `Image.Plug.Pipeline` struct.

  ### Returns

  * `{:ok, pipeline}` on success.

  * `{:error, %Image.Plug.Error{tag: :invalid_option}}` on a
    cardinality violation.

  ### Example

      iex> alias Image.Plug.Pipeline
      iex> alias Image.Plug.Pipeline.Ops.{Resize, Rotate, Sharpen}
      iex> p =
      ...>   Pipeline.new()
      ...>   |> Pipeline.append(%Sharpen{sigma: 1.0})
      ...>   |> Pipeline.append(%Resize{width: 200})
      ...>   |> Pipeline.append(%Rotate{angle: 90})
      iex> {:ok, normalised} = Image.Plug.Pipeline.Normaliser.normalise(p)
      iex> Enum.map(normalised.ops, & &1.__struct__)
      [Image.Plug.Pipeline.Ops.Resize,
       Image.Plug.Pipeline.Ops.Rotate,
       Image.Plug.Pipeline.Ops.Sharpen]

  """
  @spec normalise(Pipeline.t()) :: {:ok, Pipeline.t()} | {:error, Error.t()}
  def normalise(%Pipeline{} = pipeline) do
    with {:ok, ops} <- normalise_ops(pipeline.ops) do
      {:ok, %{pipeline | ops: ops}}
    end
  end

  @doc """
  Returns where an op comes in the canonical order of a stage.

  ### Arguments

  * `op` is an op struct, such as `Image.Plug.Pipeline.Ops.Resize`.

  ### Returns

  * An integer. Within a stage, ops run from the lowest to the highest.

  ### Example

      iex> alias Image.Plug.Pipeline.Ops
      iex> sharpen = Image.Plug.Pipeline.Normaliser.position(%Ops.Sharpen{})
      iex> sharpen > Image.Plug.Pipeline.Normaliser.position(%Ops.Blur{})
      true

  """
  @spec position(Pipeline.op()) :: integer()
  def position(op) do
    order_key(op)
  end

  defp normalise_ops(ops) do
    stages = split_stages(ops)

    with {:ok, normalised} <- normalise_stages(stages, []) do
      {:ok, join_stages(normalised)}
    end
  end

  # The stages of a chained transformation, without their boundaries.
  defp split_stages(ops) do
    ops
    |> Enum.chunk_by(&match?(%Ops.Stage{}, &1))
    |> Enum.reject(&match?([%Ops.Stage{} | _], &1))
  end

  defp normalise_stages([], normalised) do
    {:ok, Enum.reverse(normalised)}
  end

  defp normalise_stages([stage | rest], normalised) do
    with {:ok, ops} <- normalise_stage(stage) do
      normalise_stages(rest, [ops | normalised])
    end
  end

  defp normalise_stage(ops) do
    ops = Enum.reject(ops, &noop?/1)

    with :ok <- validate_cardinalities(ops) do
      ops
      |> fold_display_p3()
      |> sort()
      |> normalise_layers([])
    end
  end

  # imgix works out all of its tones in Display P3, at full precision. In one
  # op nothing is rounded to sRGB between them.
  defp fold_display_p3(ops) do
    {tones, others} = Enum.split_with(ops, &display_p3?/1)

    if match?([_, _ | _], tones) do
      [Enum.reduce(tones, %Ops.Adjust{method: :display_p3}, &fold_tone/2) | others]
    else
      ops
    end
  end

  defp display_p3?(%module{method: :display_p3}) do
    module in [Ops.Adjust, Ops.Tint, Ops.Sepia]
  end

  defp display_p3?(_op) do
    false
  end

  defp fold_tone(%Ops.Tint{} = tint, adjust) do
    %{adjust | tint: tint}
  end

  defp fold_tone(%Ops.Sepia{} = sepia, adjust) do
    %{adjust | sepia: sepia}
  end

  defp fold_tone(%Ops.Adjust{} = tone, adjust) do
    %{tone | tint: tone.tint || adjust.tint, sepia: tone.sepia || adjust.sepia}
  end

  # The ops a layer runs on its own image are a pipeline like any other.
  defp normalise_layers([], normalised) do
    {:ok, Enum.reverse(normalised)}
  end

  defp normalise_layers([%Ops.Draw{layers: layers} = draw | rest], normalised) do
    with {:ok, layers} <- normalise_layer_ops(layers, []) do
      normalise_layers(rest, [%{draw | layers: layers} | normalised])
    end
  end

  defp normalise_layers([op | rest], normalised) do
    normalise_layers(rest, [op | normalised])
  end

  defp normalise_layer_ops([], normalised) do
    {:ok, Enum.reverse(normalised)}
  end

  defp normalise_layer_ops([layer | rest], normalised) do
    with {:ok, ops} <- normalise_ops(layer.ops) do
      normalise_layer_ops(rest, [%{layer | ops: ops} | normalised])
    end
  end

  # A stage left with no ops is dropped, so its boundary goes with it.
  defp join_stages(stages) do
    stages
    |> Enum.filter(&match?([_ | _], &1))
    |> Enum.intersperse([%Ops.Stage{}])
    |> Enum.concat()
  end

  defp validate_cardinalities(ops) do
    counts =
      Enum.reduce(ops, %{}, fn op, acc ->
        Map.update(acc, op.__struct__, 1, &(&1 + 1))
      end)

    Enum.reduce_while(@single_instance_ops, :ok, fn module, _acc ->
      case Map.get(counts, module, 0) do
        n when n <= 1 ->
          {:cont, :ok}

        n ->
          {:halt,
           {:error,
            Error.new(:invalid_option, "pipeline contains multiple #{inspect(module)} ops",
              details: %{op: module, count: n}
            )}}
      end
    end)
  end

  # Stable sort by canonical position. Ops without a position (which
  # should not happen in practice — every op kind in the IR is in
  # `@order`) sort last, after every documented op.
  defp sort(ops) do
    Enum.sort_by(ops, &order_key/1)
  end

  # A flip or rotation requested before the resize sits between `Crop`
  # (25) and `Resize` (30), flip first.
  defp order_key(%Ops.Flip{before_resize: true}) do
    26
  end

  defp order_key(%Ops.Rotate{before_resize: true}) do
    27
  end

  defp order_key(%Ops.Border{order: :after_effects}) do
    95
  end

  defp order_key(%Ops.Border{order: :last}) do
    240
  end

  defp order_key(%Ops.Background{order: :last}) do
    250
  end

  # With the adjustments, as when one of them carries it.
  defp order_key(%Ops.Tint{method: :display_p3}) do
    70
  end

  defp order_key(op) do
    Map.get(@order_map, op.__struct__, 999)
  end

  defp noop?(%Ops.Resize{width: nil, height: nil, size_pct: nil}), do: true
  defp noop?(%Ops.Resize{width: nil, height: nil, size_pct: pct}) when pct in [0, +0.0], do: true
  defp noop?(%Ops.Rotate{angle: angle}) when angle == 0 or angle == +0.0, do: true
  defp noop?(%Ops.Flip{direction: nil}), do: true
  defp noop?(%Ops.Sharpen{method: :unsharp_mask, amount: amount}), do: amount == 0
  defp noop?(%Ops.Sharpen{sigma: sigma}) when sigma in [0, +0.0], do: true
  defp noop?(%Ops.Blur{sigma: sigma}) when sigma in [0, +0.0], do: true

  defp noop?(%Ops.Adjust{
         brightness: brightness,
         contrast: contrast,
         gamma: gamma,
         saturation: saturation,
         tint: nil,
         sepia: nil
       }) do
    [brightness, contrast, gamma, saturation]
    |> Enum.all?(fn multiplier -> multiplier == 1.0 end)
  end

  defp noop?(%Ops.Border{top: 0, right: 0, bottom: 0, left: 0}), do: true
  defp noop?(%Ops.Sepia{method: :threshold}), do: false
  defp noop?(%Ops.Sepia{strength: s}) when s in [0, +0.0], do: true
  defp noop?(%Ops.Tint{method: :display_p3, strength: s}) when s in [0, +0.0], do: true
  defp noop?(%Ops.Opacity{factor: 1.0}), do: true
  defp noop?(%Ops.Posterize{levels: 256}), do: true
  defp noop?(%Ops.Pixelate{scale: s}) when is_number(s) and s >= 1.0, do: true
  defp noop?(%Ops.PixelateFaces{scale: s}) when is_number(s) and s >= 1.0, do: true

  defp noop?(%Ops.Trim{mode: :explicit, top: 0, right: 0, bottom: 0, left: 0}), do: true

  # Crop with zero or negative dimensions extracts no area and is
  # treated as a no-op. The IIIF spec requires servers to reject
  # such regions; the normaliser drops them quietly so a stray
  # `region={:pixels, 0, 0, 0, 0}` doesn't crash the pipeline.
  defp noop?(%Ops.Crop{width: w, height: h}) when w <= 0 or h <= 0, do: true

  defp noop?(_), do: false
end
