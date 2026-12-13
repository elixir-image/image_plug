defmodule Image.Plug.PipelineTest do
  use ExUnit.Case, async: true
  doctest Image.Plug.Pipeline

  alias Image.Plug.Pipeline
  alias Image.Plug.Pipeline.Operations

  test "new/0 returns an empty pipeline with default Format" do
    pipeline = Pipeline.new()

    assert pipeline.operations == []
    assert pipeline.on_error == :auto
    assert pipeline.provider == nil
    assert %Operations.Format{type: :auto, quality: 85, metadata: :copyright} = pipeline.output
  end

  test "new/1 accepts overrides" do
    output = %Operations.Format{type: :webp, quality: 70}
    pipeline = Pipeline.new(output: output, on_error: :raise, provider: SomeProvider)

    assert pipeline.output == output
    assert pipeline.on_error == :raise
    assert pipeline.provider == SomeProvider
  end

  test "append/2 adds an operation to the end" do
    pipeline =
      Pipeline.new()
      |> Pipeline.append(%Operations.Rotate{angle: 90})
      |> Pipeline.append(%Operations.Flip{direction: :horizontal})

    assert [%Operations.Rotate{angle: 90}, %Operations.Flip{direction: :horizontal}] =
             pipeline.operations
  end

  test "put_output/2 replaces the format" do
    pipeline =
      Pipeline.new()
      |> Pipeline.put_output(%Operations.Format{type: :png, quality: 100, metadata: :none})

    assert %Operations.Format{type: :png} = pipeline.output
  end

  test "every operation struct module is loadable and has a struct" do
    for operation_module <- [
          Operations.Rotate,
          Operations.Trim,
          Operations.Flip,
          Operations.Resize,
          Operations.Background,
          Operations.Adjust,
          Operations.Sharpen,
          Operations.Blur,
          Operations.Border,
          Operations.Draw,
          Operations.Draw.Layer,
          Operations.Format,
          Operations.Segment
        ] do
      assert Code.ensure_loaded?(operation_module),
             "#{inspect(operation_module)} could not be loaded"

      assert function_exported?(operation_module, :__struct__, 0),
             "#{inspect(operation_module)} does not define a struct"
    end
  end

  test "Resize defaults match the documented contract" do
    assert %Operations.Resize{
             width: nil,
             height: nil,
             fit: :contain,
             gravity: :center,
             upscale?: true,
             dpr: 1,
             face_zoom: +0.0
           } = %Operations.Resize{}
  end

  test "Adjust defaults are all 1.0 (no-operation)" do
    assert %Operations.Adjust{brightness: +1.0, contrast: +1.0, gamma: +1.0, saturation: +1.0} =
             %Operations.Adjust{}
  end

  test "Flip requires an explicit direction" do
    assert_raise ArgumentError, fn ->
      struct!(Operations.Flip, [])
    end
  end

  test "Border requires an explicit color" do
    assert_raise ArgumentError, fn ->
      struct!(Operations.Border, [])
    end
  end
end
