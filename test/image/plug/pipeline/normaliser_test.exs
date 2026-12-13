defmodule Image.Plug.Pipeline.NormaliserTest do
  use ExUnit.Case, async: true
  doctest Image.Plug.Pipeline.Normaliser

  alias Image.Plug.{Error, Pipeline}
  alias Image.Plug.Pipeline.Normaliser
  alias Image.Plug.Pipeline.Operations

  test "drops a Resize operation with no dimensions" do
    pipeline =
      Pipeline.new()
      |> Pipeline.append(%Operations.Resize{})

    assert {:ok, %Pipeline{operations: []}} = Normaliser.normalise(pipeline)
  end

  test "keeps a Resize operation with width set" do
    pipeline =
      Pipeline.new()
      |> Pipeline.append(%Operations.Resize{width: 200})

    assert {:ok, %Pipeline{operations: [%Operations.Resize{width: 200}]}} =
             Normaliser.normalise(pipeline)
  end

  test "drops Rotate{angle: 0}" do
    pipeline =
      Pipeline.new()
      |> Pipeline.append(%Operations.Rotate{angle: 0})

    assert {:ok, %Pipeline{operations: []}} = Normaliser.normalise(pipeline)
  end

  test "rejects more than one Resize operation" do
    pipeline =
      Pipeline.new()
      |> Pipeline.append(%Operations.Resize{width: 100})
      |> Pipeline.append(%Operations.Resize{width: 200})

    assert {:error, %Error{tag: :invalid_option}} = Normaliser.normalise(pipeline)
  end

  test "is idempotent" do
    pipeline =
      Pipeline.new()
      |> Pipeline.append(%Operations.Rotate{angle: 0})
      |> Pipeline.append(%Operations.Resize{width: 100})

    {:ok, once} = Normaliser.normalise(pipeline)
    {:ok, twice} = Normaliser.normalise(once)

    assert once == twice
  end

  describe "canonical ordering (Sharp-style)" do
    test "reorders operations into canonical position regardless of input order" do
      # Construct in *reverse* canonical order. Normaliser must
      # reorder to: Trim -> Background -> Resize -> Rotate -> Flip
      # -> Border -> Adjust -> Colorspace -> ReplaceColor -> Blur ->
      # Sharpen -> Draw.
      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Operations.Sharpen{sigma: 1.0})
        |> Pipeline.append(%Operations.Blur{sigma: 1.0})
        |> Pipeline.append(%Operations.ReplaceColor{
          to: "#000000",
          from: "#ffffff",
          threshold: 30
        })
        |> Pipeline.append(%Operations.Colorspace{target: :srgb})
        |> Pipeline.append(%Operations.Adjust{brightness: 1.1})
        |> Pipeline.append(%Operations.Border{
          color: "#fff",
          top: 1,
          right: 1,
          bottom: 1,
          left: 1
        })
        |> Pipeline.append(%Operations.Flip{direction: :horizontal})
        |> Pipeline.append(%Operations.Rotate{angle: 90})
        |> Pipeline.append(%Operations.Resize{width: 200})
        |> Pipeline.append(%Operations.Background{color: "#000"})
        |> Pipeline.append(%Operations.Trim{mode: :border})

      {:ok, normalised} = Normaliser.normalise(pipeline)

      assert Enum.map(normalised.operations, & &1.__struct__) == [
               Operations.Trim,
               Operations.Background,
               Operations.Resize,
               Operations.Rotate,
               Operations.Flip,
               Operations.Border,
               Operations.Adjust,
               Operations.Colorspace,
               Operations.ReplaceColor,
               Operations.Blur,
               Operations.Sharpen
             ]
    end

    test "Colorspace lands between Adjust and ReplaceColor" do
      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Operations.ReplaceColor{to: "#000", from: "#fff"})
        |> Pipeline.append(%Operations.Colorspace{target: :bw})
        |> Pipeline.append(%Operations.Adjust{brightness: 1.1})

      {:ok, %Pipeline{operations: operations}} = Normaliser.normalise(pipeline)

      assert [%Operations.Adjust{}, %Operations.Colorspace{}, %Operations.ReplaceColor{}] =
               operations
    end

    test "ReplaceColor lands between Adjust and Blur" do
      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Operations.Blur{sigma: 1.0})
        |> Pipeline.append(%Operations.ReplaceColor{to: "#000000", from: "#ffffff"})
        |> Pipeline.append(%Operations.Adjust{brightness: 1.1})

      {:ok, %Pipeline{operations: operations}} = Normaliser.normalise(pipeline)

      assert [%Operations.Adjust{}, %Operations.ReplaceColor{}, %Operations.Blur{}] = operations
    end

    test "blur runs before sharpen (Sharp's rule)" do
      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Operations.Sharpen{sigma: 1.0})
        |> Pipeline.append(%Operations.Blur{sigma: 1.0})

      {:ok, normalised} = Normaliser.normalise(pipeline)

      assert [%Operations.Blur{}, %Operations.Sharpen{}] = normalised.operations
    end

    test "thumbnail-style Resize lands before any post-resize operation" do
      # Regression: the TODO calls out that Image.thumbnail/3 must
      # run before other transforms to benefit from libvips'
      # shrink-on-load. The normaliser must guarantee this even when
      # the user appends Resize last.
      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Operations.Adjust{brightness: 1.2})
        |> Pipeline.append(%Operations.Sharpen{sigma: 1.0})
        |> Pipeline.append(%Operations.Resize{width: 200})

      {:ok, %Pipeline{operations: operations}} = Normaliser.normalise(pipeline)

      resize_index = Enum.find_index(operations, &match?(%Operations.Resize{}, &1))
      adjust_index = Enum.find_index(operations, &match?(%Operations.Adjust{}, &1))
      sharpen_index = Enum.find_index(operations, &match?(%Operations.Sharpen{}, &1))

      assert resize_index < adjust_index
      assert resize_index < sharpen_index
    end

    test "a Border runs before the effects, after them, or last" do
      for {order, expected} <- [
            before_effects: [
              Operations.Border,
              Operations.Blur,
              Operations.Draw,
              Operations.Rounded
            ],
            after_effects: [
              Operations.Blur,
              Operations.Border,
              Operations.Draw,
              Operations.Rounded
            ],
            last: [Operations.Blur, Operations.Draw, Operations.Rounded, Operations.Border]
          ] do
        pipeline =
          pipeline_of([
            %Operations.Rounded{radius: 5},
            %Operations.Draw{layers: [%Operations.Draw.Layer{source: nil}]},
            %Operations.Border{color: "red", top: 1, order: order},
            %Operations.Blur{sigma: 2.0}
          ])

        assert {:ok, normalised} = Normaliser.normalise(pipeline)
        assert Enum.map(normalised.operations, & &1.__struct__) == expected
      end
    end

    test "a Background with order: :last runs after everything, the border included" do
      pipeline =
        pipeline_of([
          %Operations.Background{color: "red", order: :last},
          %Operations.Border{color: "red", top: 1, order: :last},
          %Operations.Opacity{factor: 0.5}
        ])

      assert {:ok, normalised} = Normaliser.normalise(pipeline)

      assert [%Operations.Opacity{}, %Operations.Border{}, %Operations.Background{}] =
               normalised.operations
    end

    test "trim runs before resize so the resize sees only meaningful pixels" do
      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Operations.Resize{width: 200})
        |> Pipeline.append(%Operations.Trim{mode: :border})

      {:ok, %Pipeline{operations: [%Operations.Trim{}, %Operations.Resize{}]}} =
        Normaliser.normalise(pipeline)
    end
  end

  describe "the tones of imgix" do
    test "become one Adjust, whatever their order, once and for all" do
      tint = %Operations.Tint{method: :display_p3, color: [51, 102, 153]}
      sepia = %Operations.Sepia{method: :display_p3, strength: 0.5}
      adjust = %Operations.Adjust{method: :display_p3, contrast: 1.2}

      for operations <- [[tint, sepia, adjust], [sepia, adjust, tint], [adjust, tint, sepia]] do
        assert {:ok, once} = Normaliser.normalise(%Pipeline{operations: operations})
        assert once.operations == [%{adjust | tint: tint, sepia: sepia}]
        assert {:ok, ^once} = Normaliser.normalise(once)
      end
    end

    test "leave a single tone and the tones of other CDNs as they are" do
      tint = %Operations.Tint{method: :display_p3, color: [51, 102, 153]}
      others = [%Operations.Sepia{strength: 0.5}, %Operations.Adjust{contrast: 1.2}]

      assert {:ok, %Pipeline{operations: [^tint]}} =
               Normaliser.normalise(%Pipeline{operations: [tint]})

      assert {:ok, %Pipeline{operations: operations}} =
               Normaliser.normalise(%Pipeline{operations: [tint | others]})

      assert length(operations) == 3
    end

    test "come after an enhancement, as on imgix" do
      operations = [%Operations.Adjust{method: :display_p3, contrast: 1.2}, %Operations.Enhance{}]

      assert {:ok, %Pipeline{operations: [%Operations.Enhance{}, %Operations.Adjust{}]}} =
               Normaliser.normalise(%Pipeline{operations: operations})
    end
  end

  describe "no-operation folding" do
    test "drops a sharpen that does nothing, by the field its method uses" do
      nothing = [
        %Operations.Sharpen{},
        %Operations.Sharpen{method: :unsharp_mask, sigma: 1.0, amount: 0.0}
      ]

      something = %Operations.Sharpen{method: :unsharp_mask, average: :box}

      for operation <- nothing do
        assert {:ok, %Pipeline{operations: []}} =
                 Normaliser.normalise(%Pipeline{operations: [operation]})
      end

      assert {:ok, %Pipeline{operations: [^something]}} =
               Normaliser.normalise(%Pipeline{operations: [something]})
    end

    test "drops a pixelation into blocks of a pixel, and keeps one sized from the image" do
      for module <- [Operations.Pixelate, Operations.PixelateFaces] do
        for scale <- [1, 1.0, 100.0] do
          operation = struct!(module, scale: scale)

          assert {:ok, %Pipeline{operations: []}} =
                   Normaliser.normalise(%Pipeline{operations: [operation]})
        end

        operation = struct!(module, scale: {:auto, 1})

        assert {:ok, %Pipeline{operations: [^operation]}} =
                 Normaliser.normalise(%Pipeline{operations: [operation]})
      end
    end

    test "drops Sharpen{sigma: 0}" do
      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Operations.Sharpen{sigma: 0})

      assert {:ok, %Pipeline{operations: []}} = Normaliser.normalise(pipeline)
    end

    test "drops Blur{sigma: 0}" do
      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Operations.Blur{sigma: 0})

      assert {:ok, %Pipeline{operations: []}} = Normaliser.normalise(pipeline)
    end

    test "drops Adjust with all multipliers 1.0" do
      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Operations.Adjust{})

      assert {:ok, %Pipeline{operations: []}} = Normaliser.normalise(pipeline)
    end

    test "keeps Adjust when any multiplier differs from 1.0" do
      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Operations.Adjust{brightness: 1.2})

      assert {:ok, %Pipeline{operations: [%Operations.Adjust{}]}} = Normaliser.normalise(pipeline)
    end

    test "drops a sepia or tint of no strength, but not the sepia of Cloudinary" do
      for operation <- [
            %Operations.Sepia{strength: 0.0},
            %Operations.Sepia{method: :display_p3, strength: 0.0},
            %Operations.Tint{method: :display_p3, color: [255, 0, 0], strength: 0.0}
          ] do
        assert {:ok, %Pipeline{operations: []}} =
                 Normaliser.normalise(%Pipeline{operations: [operation]})
      end

      threshold = %Operations.Sepia{method: :threshold, strength: 0.0}

      assert {:ok, %Pipeline{operations: [^threshold]}} =
               Normaliser.normalise(%Pipeline{operations: [threshold]})
    end

    test "keeps an Adjust that only tints" do
      adjust = %Operations.Adjust{
        method: :display_p3,
        sepia: %Operations.Sepia{method: :display_p3}
      }

      assert {:ok, %Pipeline{operations: [^adjust]}} =
               Normaliser.normalise(%Pipeline{operations: [adjust]})
    end

    test "drops Border with all-zero sides" do
      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Operations.Border{color: "#fff"})

      assert {:ok, %Pipeline{operations: []}} = Normaliser.normalise(pipeline)
    end

    test "drops explicit Trim with all-zero sides" do
      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Operations.Trim{mode: :explicit})

      assert {:ok, %Pipeline{operations: []}} = Normaliser.normalise(pipeline)
    end
  end

  describe "extended cardinality enforcement" do
    test "rejects more than one Trim operation" do
      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Operations.Trim{mode: :border})
        |> Pipeline.append(%Operations.Trim{mode: :border})

      assert {:error, %Error{tag: :invalid_option}} = Normaliser.normalise(pipeline)
    end

    test "rejects more than one Adjust operation" do
      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Operations.Adjust{brightness: 1.1})
        |> Pipeline.append(%Operations.Adjust{contrast: 1.1})

      assert {:error, %Error{tag: :invalid_option}} = Normaliser.normalise(pipeline)
    end
  end

  test "is idempotent across reordering and folding" do
    pipeline =
      Pipeline.new()
      |> Pipeline.append(%Operations.Sharpen{sigma: 1.0})
      |> Pipeline.append(%Operations.Resize{width: 100})
      |> Pipeline.append(%Operations.Adjust{brightness: 1.1})

    {:ok, once} = Normaliser.normalise(pipeline)
    {:ok, twice} = Normaliser.normalise(once)
    {:ok, thrice} = Normaliser.normalise(twice)

    assert once == twice
    assert twice == thrice
  end

  describe "stages" do
    defp pipeline_of(operations) do
      Enum.reduce(operations, Pipeline.new(), &Pipeline.append(&2, &1))
    end

    test "orders each stage on its own and never moves an operation across a boundary" do
      pipeline =
        pipeline_of([
          %Operations.Sharpen{sigma: 1.0},
          %Operations.Resize{width: 400},
          %Operations.Stage{},
          %Operations.Sharpen{sigma: 2.0},
          %Operations.Resize{width: 200}
        ])

      assert {:ok, %Pipeline{operations: operations}} = Normaliser.normalise(pipeline)

      assert [
               %Operations.Resize{width: 400},
               %Operations.Sharpen{sigma: 1.0},
               %Operations.Stage{},
               %Operations.Resize{width: 200},
               %Operations.Sharpen{sigma: 2.0}
             ] = operations
    end

    test "limits cardinality per stage" do
      ok =
        pipeline_of([
          %Operations.Resize{width: 400},
          %Operations.Stage{},
          %Operations.Resize{width: 200}
        ])

      assert {:ok, _pipeline} = Normaliser.normalise(ok)

      twice =
        pipeline_of([
          %Operations.Resize{width: 400},
          %Operations.Resize{width: 200},
          %Operations.Stage{}
        ])

      assert {:error, %Error{tag: :invalid_option}} = Normaliser.normalise(twice)
    end

    test "drops empty stages and their boundaries, and is idempotent" do
      pipeline =
        pipeline_of([
          %Operations.Stage{},
          %Operations.Resize{width: 400},
          %Operations.Stage{},
          %Operations.Rotate{angle: 0},
          %Operations.Stage{},
          %Operations.Stage{},
          %Operations.Blur{sigma: 2.0},
          %Operations.Stage{}
        ])

      assert {:ok, once} = Normaliser.normalise(pipeline)

      assert [%Operations.Resize{width: 400}, %Operations.Stage{}, %Operations.Blur{sigma: 2.0}] =
               once.operations

      assert {:ok, ^once} = Normaliser.normalise(once)
    end

    test "keeps the boundaries of groups, and joins those around an empty stage" do
      group = %Operations.Stage{group?: true}
      stage = %Operations.Stage{}

      pipeline =
        pipeline_of([
          %Operations.Resize{width: 400},
          group,
          %Operations.Blur{sigma: 2.0},
          group,
          %Operations.Rotate{angle: 0},
          stage,
          %Operations.Flip{direction: :horizontal},
          group,
          %Operations.Rotate{angle: 0},
          group,
          %Operations.Blur{sigma: 1.0}
        ])

      assert {:ok, normalised} = Normaliser.normalise(pipeline)

      assert [
               %Operations.Resize{},
               ^group,
               %Operations.Blur{sigma: 2.0},
               ^stage,
               %Operations.Flip{},
               ^group,
               %Operations.Blur{sigma: 1.0}
             ] = normalised.operations
    end
  end

  describe "the operations of a layer" do
    defp drawing(operations, nested \\ []) do
      {:ok, source} = Image.Plug.Source.path("/a.png")

      inner =
        for operations <- nested,
            do: %Operations.Draw{
              layers: [%Operations.Draw.Layer{source: source, operations: operations}]
            }

      layer = %Operations.Draw.Layer{source: source, operations: operations ++ inner}

      Pipeline.append(Pipeline.new(), %Operations.Draw{layers: [layer]})
    end

    test "are put in order and folded, in nested layers too" do
      operations = [
        %Operations.Blur{sigma: 2.0},
        %Operations.Rotate{angle: 0},
        %Operations.Resize{width: 50}
      ]

      assert {:ok, %Pipeline{operations: [%Operations.Draw{layers: [outer]}]}} =
               Normaliser.normalise(drawing(operations, [operations]))

      assert [
               %Operations.Resize{width: 50},
               %Operations.Blur{},
               %Operations.Draw{layers: [inner]}
             ] = outer.operations

      assert [%Operations.Resize{width: 50}, %Operations.Blur{}] = inner.operations
    end

    test "are held to the same limits" do
      twice = [%Operations.Resize{width: 50}, %Operations.Resize{width: 60}]

      assert {:error, %Error{tag: :invalid_option}} = Normaliser.normalise(drawing(twice))
      assert {:error, %Error{tag: :invalid_option}} = Normaliser.normalise(drawing([], [twice]))
    end
  end
end
