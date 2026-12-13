defmodule Image.Plug.Pipeline do
  @moduledoc """
  The canonical, provider-neutral image-processing pipeline.

  A pipeline is an ordered list of typed operation structs (under
  `Image.Plug.Pipeline.Operations.*`) plus pipeline-wide settings: the
  output format, an error policy, a debug breadcrumb identifying the
  provider that produced it, and the request headers other than `Accept`
  that the provider read to build it, which the response varies on.

  Pipelines are pure data. Behaviour lives in
  `Image.Plug.Pipeline.Interpreter` (executes operations),
  `Image.Plug.Pipeline.Encoder` (serialises the result), and
  `Image.Plug.Pipeline.Normaliser` (reorders, folds, validates).

  """

  alias Image.Plug.Pipeline.Operations

  # Every operation struct under `Image.Plug.Pipeline.Operations`. `Operations.Format`
  # is the pipeline's `:output`, not an operation.
  @type operation ::
          Operations.Adjust.t()
          | Operations.Background.t()
          | Operations.Blur.t()
          | Operations.Border.t()
          | Operations.Colorspace.t()
          | Operations.Crop.t()
          | Operations.Draw.t()
          | Operations.DropShadow.t()
          | Operations.Enhance.t()
          | Operations.Equalize.t()
          | Operations.Fade.t()
          | Operations.Flip.t()
          | Operations.IccTransform.t()
          | Operations.Opacity.t()
          | Operations.Orientation.t()
          | Operations.Pixelate.t()
          | Operations.PixelateFaces.t()
          | Operations.Posterize.t()
          | Operations.Cartoonify.t()
          | Operations.Threshold.t()
          | Operations.ReplaceColor.t()
          | Operations.Resize.t()
          | Operations.Rotate.t()
          | Operations.Rounded.t()
          | Operations.Segment.t()
          | Operations.Sepia.t()
          | Operations.Sharpen.t()
          | Operations.Stage.t()
          | Operations.Tint.t()
          | Operations.Trim.t()
          | Operations.Vignette.t()

  @type on_error ::
          :auto | :render_error_image | :fallback_to_source | :raise | {:status, 100..599}

  @type t :: %__MODULE__{
          operations: [operation()],
          output: Operations.Format.t(),
          on_error: on_error(),
          provider: nil | module(),
          vary: [String.t()]
        }

  defstruct operations: [],
            output: %Operations.Format{},
            on_error: :auto,
            provider: nil,
            vary: []

  @doc """
  Builds a new, empty pipeline.

  ### Arguments

  * `options` is a keyword list of options.

  ### Options

  * `:output` is an `Image.Plug.Pipeline.Operations.Format` struct describing
    the encoder configuration. Defaults to `%Operations.Format{}` (auto format,
    quality 85, copyright-only metadata).

  * `:on_error` is the error policy. Defaults to `:auto` — see
    `Image.Plug` for selection semantics.

  * `:provider` is an optional debug breadcrumb identifying the provider
    module that produced the pipeline.

  * `:vary` is the list of request headers, other than `Accept`, that the
    provider read to build the pipeline, such as `"DPR"`. The response
    names them in its `Vary` header. Defaults to `[]`.

  ### Returns

  * An empty `Image.Plug.Pipeline` struct.

  ### Example

      iex> p = Image.Plug.Pipeline.new()
      iex> p.operations
      []
      iex> p.output.type
      :auto

  """
  @spec new(keyword()) :: t()
  def new(options \\ []) when is_list(options) do
    %__MODULE__{
      operations: [],
      output: Keyword.get(options, :output, %Operations.Format{}),
      on_error: Keyword.get(options, :on_error, :auto),
      provider: Keyword.get(options, :provider),
      vary: Keyword.get(options, :vary, [])
    }
  end

  @doc """
  Appends an operation to a pipeline.

  ### Arguments

  * `pipeline` is an `Image.Plug.Pipeline` struct.

  * `operation` is any operation struct under `Image.Plug.Pipeline.Operations.*`.

  ### Returns

  * The pipeline with `operation` appended to `:operations`.

  ### Example

      iex> alias Image.Plug.Pipeline
      iex> alias Image.Plug.Pipeline.Operations.Rotate
      iex> p = Pipeline.append(Pipeline.new(), %Rotate{angle: 90})
      iex> length(p.operations)
      1

  """
  @spec append(t(), operation()) :: t()
  def append(%__MODULE__{} = pipeline, operation) when is_struct(operation) do
    %{pipeline | operations: pipeline.operations ++ [operation]}
  end

  @doc """
  Replaces the pipeline's output (`Operations.Format`) struct.

  ### Arguments

  * `pipeline` is an `Image.Plug.Pipeline` struct.

  * `format` is an `Image.Plug.Pipeline.Operations.Format` struct.

  ### Returns

  * The pipeline with `:output` replaced.

  ### Example

      iex> alias Image.Plug.Pipeline
      iex> alias Image.Plug.Pipeline.Operations.Format
      iex> p = Pipeline.put_output(Pipeline.new(), %Format{type: :webp, quality: 80})
      iex> p.output.type
      :webp

  """
  @spec put_output(t(), Operations.Format.t()) :: t()
  def put_output(%__MODULE__{} = pipeline, %Operations.Format{} = format) do
    %{pipeline | output: format}
  end
end
