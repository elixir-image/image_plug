defmodule Image.Plug.Pipeline.Normaliser do
  @moduledoc """
  Reorders, folds, and validates a pipeline so that two requests with
  the same semantic effect produce identical fingerprints — and so
  that order-sensitive libvips operations land in a position where
  they actually work.

  ### Stages

  A chained transformation is a list of stages separated by
  `Image.Plug.Pipeline.Operations.Stage` boundaries, each applied to the
  result of the one before. Every rule below applies to each stage on
  its own: no operation moves across a boundary, and the cardinality limits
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
     before any colour-shifting operation runs. With `order: :last` it runs
     instead after every other operation, as Cloudinary does.

  3. `%Resize{}` — runs as early as possible so libvips can
     shrink-on-load.

  4. `%Rotate{}` and then `%Flip{}`. A rotation or flip with
     `before_resize: true` runs instead just before `%Resize{}`, flip
     first, which is the order Cloudflare documents.

  5. `%Border{}` — embedded after resize because it grows the canvas.
     With `order: :after_effects` it runs instead just before `%Draw{}`,
     as imgix does, and with `order: :last` after every other operation, as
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
     before the sigma-based operations so blur/sharpen operate on the
     post-replace pixels.

  9. `%Blur{}` — Sharp explicitly runs blur before sharpen.

  10. `%Sharpen{}`.

  11. `%Draw{}` — composite layers go on top of the finished base.

  12. `%Pipeline.Operations.Segment{}` — placeholder; ordered last for now.

  ### Cardinality

  These operations must appear at most once per stage. The provider's
  options parser already de-duplicates per request, but the
  normaliser is the source of truth so any future programmatic
  pipeline-builder gets the same guarantee:

  * `Resize`, `Trim`, `Flip`, `Rotate`, `Background`, `Border`,
    `Adjust`, `Colorspace`, `ReplaceColor`, `Sharpen`, `Blur`,
    `Segment`.

  `Draw` may appear at most once but holds an arbitrary list of
  layers internally, so multiple overlay requests collapse onto
  layers of one Draw operation. The operations of a layer are normalised by the same
  rules.

  ### No-operation folding

  Drops operations whose fields make them semantically inert:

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
  the pipeline contains more than one of an operation kind that must be
  unique.

  """

  alias Image.Plug.{Error, Pipeline}
  alias Image.Plug.Pipeline.Operations

  # The canonical position of each operation kind. Lower = earlier in the
  # pipeline. The interpreter is a straight reduce; this list is the
  # only place that knows about ordering.
  @order [
    # Metadata override comes first — `Image.set_orientation/2`
    # only mutates the EXIF tag and doesn't touch pixels, so its
    # position relative to other operations is irrelevant; placing it
    # first keeps the pipeline trace readable.
    {Operations.Orientation, 5},
    {Operations.Trim, 10},
    {Operations.Background, 20},
    # Crop is an absolute extract of a sub-rectangle and runs
    # before Resize so the IIIF spec order
    # `region → size → rotation → quality → format` is preserved
    # on round-trips through the IIIF provider.
    {Operations.Crop, 25},
    {Operations.Resize, 30},
    {Operations.Rotate, 40},
    {Operations.Flip, 50},
    {Operations.Border, 60},
    # Enhance normalises the image as a whole, so the adjustments
    # asked for by name apply on top of it, as on imgix.
    {Operations.Enhance, 69},
    {Operations.Adjust, 70},
    {Operations.Equalize, 71},
    {Operations.Colorspace, 72},
    # Profile-driven colourspace conversion runs alongside the
    # named-mode Colorspace operation (`:srgb` etc).
    {Operations.IccTransform, 72},
    # Single-pass colour transforms after Adjust/Colorspace.
    {Operations.Sepia, 73},
    {Operations.Tint, 74},
    {Operations.ReplaceColor, 75},
    # Pixel-domain effects.
    {Operations.Posterize, 76},
    {Operations.Cartoonify, 76},
    {Operations.Threshold, 76},
    {Operations.Pixelate, 77},
    {Operations.PixelateFaces, 78},
    {Operations.Blur, 80},
    {Operations.Sharpen, 90},
    {Operations.Draw, 100},
    {Operations.Segment, 110},
    # Mask / silhouette / alpha adjustments come at the end so
    # they see the fully-rendered colour image.
    {Operations.Vignette, 195},
    {Operations.Fade, 200},
    {Operations.Rounded, 210},
    {Operations.DropShadow, 220},
    {Operations.Opacity, 230}
  ]

  @order_map Map.new(@order)

  # Op kinds that must appear at most once per pipeline.
  @single_instance_operations [
    Operations.Orientation,
    Operations.Trim,
    Operations.Background,
    Operations.Resize,
    Operations.Rotate,
    Operations.Flip,
    Operations.Border,
    Operations.Adjust,
    Operations.Enhance,
    Operations.Equalize,
    Operations.Colorspace,
    Operations.IccTransform,
    Operations.Sepia,
    Operations.Tint,
    Operations.ReplaceColor,
    Operations.Posterize,
    Operations.Cartoonify,
    Operations.Threshold,
    Operations.Pixelate,
    Operations.PixelateFaces,
    Operations.Blur,
    Operations.Sharpen,
    Operations.Draw,
    Operations.Segment,
    Operations.Vignette,
    Operations.Fade,
    Operations.Rounded,
    Operations.DropShadow,
    Operations.Opacity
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
      iex> alias Image.Plug.Pipeline.Operations.{Resize, Rotate, Sharpen}
      iex> p =
      ...>   Pipeline.new()
      ...>   |> Pipeline.append(%Sharpen{sigma: 1.0})
      ...>   |> Pipeline.append(%Resize{width: 200})
      ...>   |> Pipeline.append(%Rotate{angle: 90})
      iex> {:ok, normalised} = Image.Plug.Pipeline.Normaliser.normalise(p)
      iex> Enum.map(normalised.operations, & &1.__struct__)
      [Image.Plug.Pipeline.Operations.Resize,
       Image.Plug.Pipeline.Operations.Rotate,
       Image.Plug.Pipeline.Operations.Sharpen]

  """
  @spec normalise(Pipeline.t()) :: {:ok, Pipeline.t()} | {:error, Error.t()}
  def normalise(%Pipeline{} = pipeline) do
    with {:ok, operations} <- normalise_operations(pipeline.operations) do
      {:ok, %{pipeline | operations: operations}}
    end
  end

  @doc """
  Returns where an operation comes in the canonical order of a stage.

  ### Arguments

  * `operation` is an operation struct, such as `Image.Plug.Pipeline.Operations.Resize`.

  ### Returns

  * An integer. Within a stage, operations run from the lowest to the highest.

  ### Example

      iex> alias Image.Plug.Pipeline.Operations
      iex> sharpen = Image.Plug.Pipeline.Normaliser.position(%Operations.Sharpen{})
      iex> sharpen > Image.Plug.Pipeline.Normaliser.position(%Operations.Blur{})
      true

  """
  @spec position(Pipeline.operation()) :: integer()
  def position(operation) do
    order_key(operation)
  end

  defp normalise_operations(operations) do
    {stages, boundaries} = split_stages(operations)

    with {:ok, normalised} <- normalise_stages(stages, []) do
      {:ok, join_stages(normalised, boundaries)}
    end
  end

  # The stages of a chained transformation, and the boundary before each one
  # after the first.
  defp split_stages(operations) do
    operations
    |> Enum.chunk_by(&match?(%Operations.Stage{}, &1))
    |> Enum.reduce({[[]], []}, &add_chunk/2)
    |> then(fn {stages, boundaries} -> {Enum.reverse(stages), Enum.reverse(boundaries)} end)
  end

  # Each boundary starts a stage, so two in a row hold an empty one.
  defp add_chunk([%Operations.Stage{} | _] = boundaries, {stages, before}) do
    {List.duplicate([], length(boundaries)) ++ stages, Enum.reverse(boundaries) ++ before}
  end

  defp add_chunk(operations, {[current | stages], before}) do
    {[current ++ operations | stages], before}
  end

  defp normalise_stages([], normalised) do
    {:ok, Enum.reverse(normalised)}
  end

  defp normalise_stages([stage | rest], normalised) do
    with {:ok, operations} <- normalise_stage(stage) do
      normalise_stages(rest, [operations | normalised])
    end
  end

  defp normalise_stage(operations) do
    operations = Enum.reject(operations, &no_operation?/1)

    with :ok <- validate_cardinalities(operations) do
      operations
      |> fold_display_p3()
      |> sort()
      |> normalise_layers([])
    end
  end

  # imgix works out all of its tones in Display P3, at full precision. In one
  # operation nothing is rounded to sRGB between them.
  defp fold_display_p3(operations) do
    {tones, others} = Enum.split_with(operations, &display_p3?/1)

    if match?([_, _ | _], tones) do
      [Enum.reduce(tones, %Operations.Adjust{method: :display_p3}, &fold_tone/2) | others]
    else
      operations
    end
  end

  defp display_p3?(%module{method: :display_p3}) do
    module in [Operations.Adjust, Operations.Tint, Operations.Sepia]
  end

  defp display_p3?(_op) do
    false
  end

  defp fold_tone(%Operations.Tint{} = tint, adjust) do
    %{adjust | tint: tint}
  end

  defp fold_tone(%Operations.Sepia{} = sepia, adjust) do
    %{adjust | sepia: sepia}
  end

  defp fold_tone(%Operations.Adjust{} = tone, adjust) do
    %{tone | tint: tone.tint || adjust.tint, sepia: tone.sepia || adjust.sepia}
  end

  # The operations a layer runs on its own image are a pipeline like any other.
  defp normalise_layers([], normalised) do
    {:ok, Enum.reverse(normalised)}
  end

  defp normalise_layers([%Operations.Draw{layers: layers} = draw | rest], normalised) do
    with {:ok, layers} <- normalise_layer_operations(layers, []) do
      normalise_layers(rest, [%{draw | layers: layers} | normalised])
    end
  end

  defp normalise_layers([operation | rest], normalised) do
    normalise_layers(rest, [operation | normalised])
  end

  defp normalise_layer_operations([], normalised) do
    {:ok, Enum.reverse(normalised)}
  end

  defp normalise_layer_operations([layer | rest], normalised) do
    with {:ok, operations} <- normalise_operations(layer.operations) do
      normalise_layer_operations(rest, [%{layer | operations: operations} | normalised])
    end
  end

  # A stage left with no operations is dropped, and the boundaries around it
  # become one, which is a group's only when both were.
  defp join_stages([first | rest], boundaries) do
    rest
    |> Enum.zip(boundaries)
    |> Enum.reduce({Enum.reverse(first), nil}, &join_stage/2)
    |> elem(0)
    |> Enum.reverse()
  end

  defp join_stage({[], boundary}, {joined, pending}) do
    {joined, merge_boundary(pending, boundary)}
  end

  defp join_stage({operations, _boundary}, {[], _pending}) do
    {Enum.reverse(operations), nil}
  end

  defp join_stage({operations, boundary}, {joined, pending}) do
    {Enum.reverse(operations) ++ [merge_boundary(pending, boundary) | joined], nil}
  end

  defp merge_boundary(nil, boundary) do
    boundary
  end

  defp merge_boundary(%Operations.Stage{group?: first}, %Operations.Stage{group?: second}) do
    %Operations.Stage{group?: first and second}
  end

  defp validate_cardinalities(operations) do
    counts =
      Enum.reduce(operations, %{}, fn operation, acc ->
        Map.update(acc, operation.__struct__, 1, &(&1 + 1))
      end)

    Enum.reduce_while(@single_instance_operations, :ok, fn module, _acc ->
      case Map.get(counts, module, 0) do
        n when n <= 1 ->
          {:cont, :ok}

        n ->
          {:halt,
           {:error,
            Error.new(:invalid_option, "pipeline contains multiple #{inspect(module)} operations",
              details: %{operation: module, count: n}
            )}}
      end
    end)
  end

  # Stable sort by canonical position. Operations without a position (which
  # should not happen in practice — every operation kind in the IR is in
  # `@order`) sort last, after every documented operation.
  defp sort(operations) do
    Enum.sort_by(operations, &order_key/1)
  end

  # A flip or rotation requested before the resize sits between `Crop`
  # (25) and `Resize` (30), flip first.
  defp order_key(%Operations.Flip{before_resize: true}) do
    26
  end

  defp order_key(%Operations.Rotate{before_resize: true}) do
    27
  end

  defp order_key(%Operations.Border{order: :after_effects}) do
    95
  end

  defp order_key(%Operations.Border{order: :last}) do
    240
  end

  defp order_key(%Operations.Background{order: :last}) do
    250
  end

  # With the adjustments, as when one of them carries it.
  defp order_key(%Operations.Tint{method: :display_p3}) do
    70
  end

  defp order_key(operation) do
    Map.get(@order_map, operation.__struct__, 999)
  end

  defp no_operation?(%Operations.Resize{width: nil, height: nil, size_pct: nil, largest?: false}) do
    true
  end

  defp no_operation?(%Operations.Resize{width: nil, height: nil, size_pct: pct})
       when pct in [0, +0.0] do
    true
  end

  defp no_operation?(%Operations.Rotate{angle: angle}) when angle == 0 or angle == +0.0 do
    true
  end

  defp no_operation?(%Operations.Flip{direction: nil}) do
    true
  end

  defp no_operation?(%Operations.Sharpen{method: :unsharp_mask, amount: amount}) do
    amount == 0
  end

  defp no_operation?(%Operations.Sharpen{sigma: sigma}) when sigma in [0, +0.0] do
    true
  end

  defp no_operation?(%Operations.Blur{sigma: sigma}) when sigma in [0, +0.0] do
    true
  end

  defp no_operation?(%Operations.Adjust{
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

  defp no_operation?(%Operations.Border{top: 0, right: 0, bottom: 0, left: 0}) do
    true
  end

  defp no_operation?(%Operations.Sepia{method: :threshold}) do
    false
  end

  defp no_operation?(%Operations.Sepia{strength: s}) when s in [0, +0.0] do
    true
  end

  defp no_operation?(%Operations.Tint{method: :display_p3, strength: s}) when s in [0, +0.0] do
    true
  end

  defp no_operation?(%Operations.Opacity{factor: 1.0}) do
    true
  end

  defp no_operation?(%Operations.Pixelate{scale: s}) when is_number(s) and s >= 1.0 do
    true
  end

  defp no_operation?(%Operations.PixelateFaces{scale: s}) when is_number(s) and s >= 1.0 do
    true
  end

  defp no_operation?(%Operations.Trim{mode: :explicit, top: 0, right: 0, bottom: 0, left: 0}) do
    true
  end

  # Crop with zero or negative dimensions extracts no area and is
  # treated as a no-operation. The IIIF spec requires servers to reject
  # such regions; the normaliser drops them quietly so a stray
  # `region={:pixels, 0, 0, 0, 0}` doesn't crash the pipeline.
  defp no_operation?(%Operations.Crop{units: units, width: w, height: h})
       when units != :square and (w <= 0 or h <= 0) do
    true
  end

  defp no_operation?(_) do
    false
  end
end
