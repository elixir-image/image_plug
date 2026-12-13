defmodule Image.Plug.Pipeline.NormaliserTest do
  use ExUnit.Case, async: true
  doctest Image.Plug.Pipeline.Normaliser

  alias Image.Plug.{Error, Pipeline}
  alias Image.Plug.Pipeline.Normaliser
  alias Image.Plug.Pipeline.Ops

  test "drops a Resize op with no dimensions" do
    pipeline = Pipeline.new() |> Pipeline.append(%Ops.Resize{})

    assert {:ok, %Pipeline{ops: []}} = Normaliser.normalise(pipeline)
  end

  test "keeps a Resize op with width set" do
    pipeline = Pipeline.new() |> Pipeline.append(%Ops.Resize{width: 200})

    assert {:ok, %Pipeline{ops: [%Ops.Resize{width: 200}]}} = Normaliser.normalise(pipeline)
  end

  test "drops Rotate{angle: 0}" do
    pipeline = Pipeline.new() |> Pipeline.append(%Ops.Rotate{angle: 0})

    assert {:ok, %Pipeline{ops: []}} = Normaliser.normalise(pipeline)
  end

  test "rejects more than one Resize op" do
    pipeline =
      Pipeline.new()
      |> Pipeline.append(%Ops.Resize{width: 100})
      |> Pipeline.append(%Ops.Resize{width: 200})

    assert {:error, %Error{tag: :invalid_option}} = Normaliser.normalise(pipeline)
  end

  test "is idempotent" do
    pipeline =
      Pipeline.new()
      |> Pipeline.append(%Ops.Rotate{angle: 0})
      |> Pipeline.append(%Ops.Resize{width: 100})

    {:ok, once} = Normaliser.normalise(pipeline)
    {:ok, twice} = Normaliser.normalise(once)

    assert once == twice
  end

  describe "canonical ordering (Sharp-style)" do
    test "reorders ops into canonical position regardless of input order" do
      # Construct in *reverse* canonical order. Normaliser must
      # reorder to: Trim -> Background -> Resize -> Rotate -> Flip
      # -> Border -> Adjust -> Colorspace -> ReplaceColor -> Blur ->
      # Sharpen -> Draw.
      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Ops.Sharpen{sigma: 1.0})
        |> Pipeline.append(%Ops.Blur{sigma: 1.0})
        |> Pipeline.append(%Ops.ReplaceColor{to: "#000000", from: "#ffffff", threshold: 30})
        |> Pipeline.append(%Ops.Colorspace{target: :srgb})
        |> Pipeline.append(%Ops.Adjust{brightness: 1.1})
        |> Pipeline.append(%Ops.Border{color: "#fff", top: 1, right: 1, bottom: 1, left: 1})
        |> Pipeline.append(%Ops.Flip{direction: :horizontal})
        |> Pipeline.append(%Ops.Rotate{angle: 90})
        |> Pipeline.append(%Ops.Resize{width: 200})
        |> Pipeline.append(%Ops.Background{color: "#000"})
        |> Pipeline.append(%Ops.Trim{mode: :border})

      {:ok, normalised} = Normaliser.normalise(pipeline)

      assert Enum.map(normalised.ops, & &1.__struct__) == [
               Ops.Trim,
               Ops.Background,
               Ops.Resize,
               Ops.Rotate,
               Ops.Flip,
               Ops.Border,
               Ops.Adjust,
               Ops.Colorspace,
               Ops.ReplaceColor,
               Ops.Blur,
               Ops.Sharpen
             ]
    end

    test "Colorspace lands between Adjust and ReplaceColor" do
      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Ops.ReplaceColor{to: "#000", from: "#fff"})
        |> Pipeline.append(%Ops.Colorspace{target: :bw})
        |> Pipeline.append(%Ops.Adjust{brightness: 1.1})

      {:ok, %Pipeline{ops: ops}} = Normaliser.normalise(pipeline)

      assert [%Ops.Adjust{}, %Ops.Colorspace{}, %Ops.ReplaceColor{}] = ops
    end

    test "ReplaceColor lands between Adjust and Blur" do
      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Ops.Blur{sigma: 1.0})
        |> Pipeline.append(%Ops.ReplaceColor{to: "#000000", from: "#ffffff"})
        |> Pipeline.append(%Ops.Adjust{brightness: 1.1})

      {:ok, %Pipeline{ops: ops}} = Normaliser.normalise(pipeline)

      assert [%Ops.Adjust{}, %Ops.ReplaceColor{}, %Ops.Blur{}] = ops
    end

    test "blur runs before sharpen (Sharp's rule)" do
      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Ops.Sharpen{sigma: 1.0})
        |> Pipeline.append(%Ops.Blur{sigma: 1.0})

      {:ok, normalised} = Normaliser.normalise(pipeline)

      assert [%Ops.Blur{}, %Ops.Sharpen{}] = normalised.ops
    end

    test "thumbnail-style Resize lands before any post-resize op" do
      # Regression: the TODO calls out that Image.thumbnail/3 must
      # run before other transforms to benefit from libvips'
      # shrink-on-load. The normaliser must guarantee this even when
      # the user appends Resize last.
      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Ops.Adjust{brightness: 1.2})
        |> Pipeline.append(%Ops.Sharpen{sigma: 1.0})
        |> Pipeline.append(%Ops.Resize{width: 200})

      {:ok, %Pipeline{ops: ops}} = Normaliser.normalise(pipeline)

      resize_index = Enum.find_index(ops, &match?(%Ops.Resize{}, &1))
      adjust_index = Enum.find_index(ops, &match?(%Ops.Adjust{}, &1))
      sharpen_index = Enum.find_index(ops, &match?(%Ops.Sharpen{}, &1))

      assert resize_index < adjust_index
      assert resize_index < sharpen_index
    end

    test "a Border runs before the effects, after them, or last" do
      for {order, expected} <- [
            before_effects: [Ops.Border, Ops.Blur, Ops.Draw, Ops.Rounded],
            after_effects: [Ops.Blur, Ops.Border, Ops.Draw, Ops.Rounded],
            last: [Ops.Blur, Ops.Draw, Ops.Rounded, Ops.Border]
          ] do
        pipeline =
          pipeline_of([
            %Ops.Rounded{radius: 5},
            %Ops.Draw{layers: [%Ops.Draw.Layer{source: nil}]},
            %Ops.Border{color: "red", top: 1, order: order},
            %Ops.Blur{sigma: 2.0}
          ])

        assert {:ok, normalised} = Normaliser.normalise(pipeline)
        assert Enum.map(normalised.ops, & &1.__struct__) == expected
      end
    end

    test "a Background with order: :last runs after everything, the border included" do
      pipeline =
        pipeline_of([
          %Ops.Background{color: "red", order: :last},
          %Ops.Border{color: "red", top: 1, order: :last},
          %Ops.Opacity{factor: 0.5}
        ])

      assert {:ok, normalised} = Normaliser.normalise(pipeline)

      assert [%Ops.Opacity{}, %Ops.Border{}, %Ops.Background{}] = normalised.ops
    end

    test "trim runs before resize so the resize sees only meaningful pixels" do
      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Ops.Resize{width: 200})
        |> Pipeline.append(%Ops.Trim{mode: :border})

      {:ok, %Pipeline{ops: [%Ops.Trim{}, %Ops.Resize{}]}} = Normaliser.normalise(pipeline)
    end
  end

  describe "the tones of imgix" do
    test "become one Adjust, whatever their order, once and for all" do
      tint = %Ops.Tint{method: :display_p3, color: [51, 102, 153]}
      sepia = %Ops.Sepia{method: :display_p3, strength: 0.5}
      adjust = %Ops.Adjust{method: :display_p3, contrast: 1.2}

      for ops <- [[tint, sepia, adjust], [sepia, adjust, tint], [adjust, tint, sepia]] do
        assert {:ok, once} = Normaliser.normalise(%Pipeline{ops: ops})
        assert once.ops == [%{adjust | tint: tint, sepia: sepia}]
        assert {:ok, ^once} = Normaliser.normalise(once)
      end
    end

    test "leave a single tone and the tones of other CDNs as they are" do
      tint = %Ops.Tint{method: :display_p3, color: [51, 102, 153]}
      others = [%Ops.Sepia{strength: 0.5}, %Ops.Adjust{contrast: 1.2}]

      assert {:ok, %Pipeline{ops: [^tint]}} = Normaliser.normalise(%Pipeline{ops: [tint]})
      assert {:ok, %Pipeline{ops: ops}} = Normaliser.normalise(%Pipeline{ops: [tint | others]})
      assert length(ops) == 3
    end

    test "come after an enhancement, as on imgix" do
      ops = [%Ops.Adjust{method: :display_p3, contrast: 1.2}, %Ops.Enhance{}]

      assert {:ok, %Pipeline{ops: [%Ops.Enhance{}, %Ops.Adjust{}]}} =
               Normaliser.normalise(%Pipeline{ops: ops})
    end
  end

  describe "no-op folding" do
    test "drops a sharpen that does nothing, by the field its method uses" do
      nothing = [%Ops.Sharpen{}, %Ops.Sharpen{method: :unsharp_mask, sigma: 1.0, amount: 0.0}]
      something = %Ops.Sharpen{method: :unsharp_mask, average: :box}

      for op <- nothing do
        assert {:ok, %Pipeline{ops: []}} = Normaliser.normalise(%Pipeline{ops: [op]})
      end

      assert {:ok, %Pipeline{ops: [^something]}} =
               Normaliser.normalise(%Pipeline{ops: [something]})
    end

    test "drops a pixelation into blocks of a pixel, and keeps one sized from the image" do
      for module <- [Ops.Pixelate, Ops.PixelateFaces] do
        for scale <- [1, 1.0, 100.0] do
          op = struct!(module, scale: scale)
          assert {:ok, %Pipeline{ops: []}} = Normaliser.normalise(%Pipeline{ops: [op]})
        end

        op = struct!(module, scale: {:auto, 1})
        assert {:ok, %Pipeline{ops: [^op]}} = Normaliser.normalise(%Pipeline{ops: [op]})
      end
    end

    test "drops Sharpen{sigma: 0}" do
      pipeline = Pipeline.new() |> Pipeline.append(%Ops.Sharpen{sigma: 0})

      assert {:ok, %Pipeline{ops: []}} = Normaliser.normalise(pipeline)
    end

    test "drops Blur{sigma: 0}" do
      pipeline = Pipeline.new() |> Pipeline.append(%Ops.Blur{sigma: 0})

      assert {:ok, %Pipeline{ops: []}} = Normaliser.normalise(pipeline)
    end

    test "drops Adjust with all multipliers 1.0" do
      pipeline = Pipeline.new() |> Pipeline.append(%Ops.Adjust{})

      assert {:ok, %Pipeline{ops: []}} = Normaliser.normalise(pipeline)
    end

    test "keeps Adjust when any multiplier differs from 1.0" do
      pipeline = Pipeline.new() |> Pipeline.append(%Ops.Adjust{brightness: 1.2})

      assert {:ok, %Pipeline{ops: [%Ops.Adjust{}]}} = Normaliser.normalise(pipeline)
    end

    test "drops a sepia or tint of no strength, but not the sepia of Cloudinary" do
      for op <- [
            %Ops.Sepia{strength: 0.0},
            %Ops.Sepia{method: :display_p3, strength: 0.0},
            %Ops.Tint{method: :display_p3, color: [255, 0, 0], strength: 0.0}
          ] do
        assert {:ok, %Pipeline{ops: []}} = Normaliser.normalise(%Pipeline{ops: [op]})
      end

      threshold = %Ops.Sepia{method: :threshold, strength: 0.0}

      assert {:ok, %Pipeline{ops: [^threshold]}} =
               Normaliser.normalise(%Pipeline{ops: [threshold]})
    end

    test "keeps an Adjust that only tints" do
      adjust = %Ops.Adjust{method: :display_p3, sepia: %Ops.Sepia{method: :display_p3}}

      assert {:ok, %Pipeline{ops: [^adjust]}} = Normaliser.normalise(%Pipeline{ops: [adjust]})
    end

    test "drops Border with all-zero sides" do
      pipeline =
        Pipeline.new() |> Pipeline.append(%Ops.Border{color: "#fff"})

      assert {:ok, %Pipeline{ops: []}} = Normaliser.normalise(pipeline)
    end

    test "drops explicit Trim with all-zero sides" do
      pipeline =
        Pipeline.new() |> Pipeline.append(%Ops.Trim{mode: :explicit})

      assert {:ok, %Pipeline{ops: []}} = Normaliser.normalise(pipeline)
    end
  end

  describe "extended cardinality enforcement" do
    test "rejects more than one Trim op" do
      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Ops.Trim{mode: :border})
        |> Pipeline.append(%Ops.Trim{mode: :border})

      assert {:error, %Error{tag: :invalid_option}} = Normaliser.normalise(pipeline)
    end

    test "rejects more than one Adjust op" do
      pipeline =
        Pipeline.new()
        |> Pipeline.append(%Ops.Adjust{brightness: 1.1})
        |> Pipeline.append(%Ops.Adjust{contrast: 1.1})

      assert {:error, %Error{tag: :invalid_option}} = Normaliser.normalise(pipeline)
    end
  end

  test "is idempotent across reordering and folding" do
    pipeline =
      Pipeline.new()
      |> Pipeline.append(%Ops.Sharpen{sigma: 1.0})
      |> Pipeline.append(%Ops.Resize{width: 100})
      |> Pipeline.append(%Ops.Adjust{brightness: 1.1})

    {:ok, once} = Normaliser.normalise(pipeline)
    {:ok, twice} = Normaliser.normalise(once)
    {:ok, thrice} = Normaliser.normalise(twice)

    assert once == twice
    assert twice == thrice
  end

  describe "stages" do
    defp pipeline_of(ops) do
      Enum.reduce(ops, Pipeline.new(), &Pipeline.append(&2, &1))
    end

    test "orders each stage on its own and never moves an op across a boundary" do
      pipeline =
        pipeline_of([
          %Ops.Sharpen{sigma: 1.0},
          %Ops.Resize{width: 400},
          %Ops.Stage{},
          %Ops.Sharpen{sigma: 2.0},
          %Ops.Resize{width: 200}
        ])

      assert {:ok, %Pipeline{ops: ops}} = Normaliser.normalise(pipeline)

      assert [
               %Ops.Resize{width: 400},
               %Ops.Sharpen{sigma: 1.0},
               %Ops.Stage{},
               %Ops.Resize{width: 200},
               %Ops.Sharpen{sigma: 2.0}
             ] = ops
    end

    test "limits cardinality per stage" do
      ok = pipeline_of([%Ops.Resize{width: 400}, %Ops.Stage{}, %Ops.Resize{width: 200}])
      assert {:ok, _pipeline} = Normaliser.normalise(ok)

      twice = pipeline_of([%Ops.Resize{width: 400}, %Ops.Resize{width: 200}, %Ops.Stage{}])
      assert {:error, %Error{tag: :invalid_option}} = Normaliser.normalise(twice)
    end

    test "drops empty stages and their boundaries, and is idempotent" do
      pipeline =
        pipeline_of([
          %Ops.Stage{},
          %Ops.Resize{width: 400},
          %Ops.Stage{},
          %Ops.Rotate{angle: 0},
          %Ops.Stage{},
          %Ops.Stage{},
          %Ops.Blur{sigma: 2.0},
          %Ops.Stage{}
        ])

      assert {:ok, once} = Normaliser.normalise(pipeline)
      assert [%Ops.Resize{width: 400}, %Ops.Stage{}, %Ops.Blur{sigma: 2.0}] = once.ops
      assert {:ok, ^once} = Normaliser.normalise(once)
    end
  end

  describe "the ops of a layer" do
    defp drawing(ops, nested \\ []) do
      {:ok, source} = Image.Plug.Source.path("/a.png")

      inner =
        for ops <- nested, do: %Ops.Draw{layers: [%Ops.Draw.Layer{source: source, ops: ops}]}

      layer = %Ops.Draw.Layer{source: source, ops: ops ++ inner}

      Pipeline.append(Pipeline.new(), %Ops.Draw{layers: [layer]})
    end

    test "are put in order and folded, in nested layers too" do
      ops = [%Ops.Blur{sigma: 2.0}, %Ops.Rotate{angle: 0}, %Ops.Resize{width: 50}]

      assert {:ok, %Pipeline{ops: [%Ops.Draw{layers: [outer]}]}} =
               Normaliser.normalise(drawing(ops, [ops]))

      assert [%Ops.Resize{width: 50}, %Ops.Blur{}, %Ops.Draw{layers: [inner]}] = outer.ops
      assert [%Ops.Resize{width: 50}, %Ops.Blur{}] = inner.ops
    end

    test "are held to the same limits" do
      twice = [%Ops.Resize{width: 50}, %Ops.Resize{width: 60}]

      assert {:error, %Error{tag: :invalid_option}} = Normaliser.normalise(drawing(twice))
      assert {:error, %Error{tag: :invalid_option}} = Normaliser.normalise(drawing([], [twice]))
    end
  end
end
