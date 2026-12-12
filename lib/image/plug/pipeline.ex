defmodule Image.Plug.Pipeline do
  @moduledoc """
  The canonical, provider-neutral image-processing pipeline.

  A pipeline is an ordered list of typed operation structs (under
  `Image.Plug.Pipeline.Ops.*`) plus pipeline-wide settings: the
  output format, an error policy, and a debug breadcrumb identifying
  the provider that produced it.

  Pipelines are pure data. Behaviour lives in
  `Image.Plug.Pipeline.Interpreter` (executes ops),
  `Image.Plug.Pipeline.Encoder` (serialises the result), and
  `Image.Plug.Pipeline.Normaliser` (reorders, folds, validates).

  """

  alias Image.Plug.Pipeline.Ops

  # Every operation struct under `Image.Plug.Pipeline.Ops`. `Ops.Format`
  # is the pipeline's `:output`, not an op.
  @type op ::
          Ops.Adjust.t()
          | Ops.Background.t()
          | Ops.Blur.t()
          | Ops.Border.t()
          | Ops.Colorspace.t()
          | Ops.Crop.t()
          | Ops.Draw.t()
          | Ops.DropShadow.t()
          | Ops.Enhance.t()
          | Ops.Equalize.t()
          | Ops.Fade.t()
          | Ops.Flip.t()
          | Ops.IccTransform.t()
          | Ops.Opacity.t()
          | Ops.Orientation.t()
          | Ops.Pixelate.t()
          | Ops.PixelateFaces.t()
          | Ops.Posterize.t()
          | Ops.ReplaceColor.t()
          | Ops.Resize.t()
          | Ops.Rotate.t()
          | Ops.Rounded.t()
          | Ops.Segment.t()
          | Ops.Sepia.t()
          | Ops.Sharpen.t()
          | Ops.Stage.t()
          | Ops.Tint.t()
          | Ops.Trim.t()
          | Ops.Vignette.t()

  @type on_error ::
          :auto | :render_error_image | :fallback_to_source | :raise | {:status, 100..599}

  @type t :: %__MODULE__{
          ops: [op()],
          output: Ops.Format.t(),
          on_error: on_error(),
          provider: nil | module()
        }

  defstruct ops: [],
            output: %Ops.Format{},
            on_error: :auto,
            provider: nil

  @doc """
  Builds a new, empty pipeline.

  ### Arguments

  * `options` is a keyword list of options.

  ### Options

  * `:output` is an `Image.Plug.Pipeline.Ops.Format` struct describing
    the encoder configuration. Defaults to `%Ops.Format{}` (auto format,
    quality 85, copyright-only metadata).

  * `:on_error` is the error policy. Defaults to `:auto` — see
    `Image.Plug` for selection semantics.

  * `:provider` is an optional debug breadcrumb identifying the provider
    module that produced the pipeline.

  ### Returns

  * An empty `Image.Plug.Pipeline` struct.

  ### Example

      iex> p = Image.Plug.Pipeline.new()
      iex> p.ops
      []
      iex> p.output.type
      :auto

  """
  @spec new(keyword()) :: t()
  def new(options \\ []) when is_list(options) do
    %__MODULE__{
      ops: [],
      output: Keyword.get(options, :output, %Ops.Format{}),
      on_error: Keyword.get(options, :on_error, :auto),
      provider: Keyword.get(options, :provider)
    }
  end

  @doc """
  Appends an operation to a pipeline.

  ### Arguments

  * `pipeline` is an `Image.Plug.Pipeline` struct.

  * `op` is any operation struct under `Image.Plug.Pipeline.Ops.*`.

  ### Returns

  * The pipeline with `op` appended to `:ops`.

  ### Example

      iex> alias Image.Plug.Pipeline
      iex> alias Image.Plug.Pipeline.Ops.Rotate
      iex> p = Pipeline.append(Pipeline.new(), %Rotate{angle: 90})
      iex> length(p.ops)
      1

  """
  @spec append(t(), op()) :: t()
  def append(%__MODULE__{} = pipeline, op) when is_struct(op) do
    %{pipeline | ops: pipeline.ops ++ [op]}
  end

  @doc """
  Replaces the pipeline's output (`Ops.Format`) struct.

  ### Arguments

  * `pipeline` is an `Image.Plug.Pipeline` struct.

  * `format` is an `Image.Plug.Pipeline.Ops.Format` struct.

  ### Returns

  * The pipeline with `:output` replaced.

  ### Example

      iex> alias Image.Plug.Pipeline
      iex> alias Image.Plug.Pipeline.Ops.Format
      iex> p = Pipeline.put_output(Pipeline.new(), %Format{type: :webp, quality: 80})
      iex> p.output.type
      :webp

  """
  @spec put_output(t(), Ops.Format.t()) :: t()
  def put_output(%__MODULE__{} = pipeline, %Ops.Format{} = format) do
    %{pipeline | output: format}
  end
end
