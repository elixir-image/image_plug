defmodule Image.Plug.Provider.Imgix.WatermarkTest do
  use ExUnit.Case, async: true

  doctest Image.Plug.Provider.Imgix.Watermark

  alias Image.Plug.Error
  alias Image.Plug.Pipeline.{Interpreter, Normaliser, Operations}
  alias Image.Plug.Provider.Imgix.{Options, Watermark}

  @mark "mark=https%3A%2F%2Fexample.com%2Fmark.png"

  # Renders a 100×50 red mark on a 1200×800 blue base, as the live
  # probes did, and returns the red pixels' runs across and down.
  defp render(query) do
    {:ok, parsed} = Options.parse("w=1200&" <> query)
    {:ok, pipeline} = Normaliser.normalise(parsed)
    base = Image.new!(1200, 800, color: :blue)
    mark = Image.new!(100, 50, color: :red)

    {:ok, rendered} =
      Interpreter.execute(pipeline, base, resolve_layer_source: fn _source -> {:ok, mark} end)

    red = Vix.Vips.Operation.extract_band!(rendered, 0)
    mask = Vix.Vips.Operation.relational_const!(red, :VIPS_OPERATION_RELATIONAL_MORE, [127.0])
    {:ok, {columns, rows}} = Vix.Vips.Operation.project(mask)
    {runs(columns), runs(rows)}
  end

  defp runs(projection) do
    {:ok, values} = Image.to_list(projection)

    values
    |> List.flatten()
    |> Enum.with_index()
    |> Enum.chunk_by(fn {count, _index} -> count > 0 end)
    |> Enum.filter(fn [{count, _index} | _] -> count > 0 end)
    |> Enum.map(fn [{_count, start} | _] = run -> {start, length(run)} end)
  end

  # The box of a single mark: `{x, y, width, height}`.
  defp box(query) do
    case render(query) do
      {[{x, width}], [{y, height}]} -> {x, y, width, height}
      {[], []} -> :none
    end
  end

  describe "placement, measured on imgix (2026-12-11)" do
    test "aligns to bottom,right by default, padded 5 pixels" do
      for {query, expected} <- [
            {"", {1095, 745, 100, 50}},
            {"&mark-align=middle,center", {550, 375, 100, 50}},
            {"&mark-align=top,left", {5, 5, 100, 50}},
            {"&mark-align=top,left&mark-pad=0", {0, 0, 100, 50}},
            {"&mark-align=top", {1095, 5, 100, 50}},
            {"&mark-align=left", {5, 745, 100, 50}},
            {"&mark-pad=20", {1080, 730, 100, 50}},
            {"&mark-pad=0.1", {980, 670, 100, 50}}
          ] do
        assert {query, box(@mark <> query)} == {query, expected}
      end
    end

    test "mark-x and mark-y place the anchor point, replacing their axis's alignment" do
      for {query, expected} <- [
            {"&mark-x=100", {100, 745, 100, 50}},
            {"&mark-x=100&mark-y=200", {100, 200, 100, 50}},
            {"&mark-x=100&mark-pad=50", {100, 700, 100, 50}},
            {"&mark-x=0.25&mark-y=0.5", {300, 400, 100, 50}},
            {"&mark-x=-50&mark-y=-20", {0, 0, 50, 30}},
            {"&mark-x=600&mark-y=400&mark-anchor=center", {550, 375, 100, 50}},
            {"&mark-x=600&mark-y=400&mark-anchor=right", {500, 375, 100, 50}},
            {"&mark-x=600&mark-y=400&mark-anchor=top", {550, 400, 100, 50}},
            {"&mark-x=600&mark-y=400&mark-anchor=bottom,right", {500, 350, 100, 50}},
            {"&mark-x=600&mark-y=400&mark-anchor=0.5,1", {550, 350, 100, 50}}
          ] do
        assert {query, box(@mark <> query)} == {query, expected}
      end
    end

    test "unhyphenated spellings are the same parameters" do
      assert box(@mark <> "&markpad=40") == {1060, 710, 100, 50}
      assert box(@mark <> "&markx=100&marky=100") == {100, 100, 100, 50}
      assert box(@mark <> "&markw=200") == {995, 695, 200, 100}
    end
  end

  describe "size and fit, measured on imgix (2026-12-11)" do
    test "mark-w and mark-h are pixels or a fraction of the base less the padding" do
      for {query, expected} <- [
            {"&mark-w=200", {995, 695, 200, 100}},
            {"&mark-h=100", {995, 695, 200, 100}},
            {"&mark-w=200&mark-h=200", {995, 695, 200, 100}},
            {"&mark-w=200&mark-h=200&mark-fit=crop", {995, 595, 200, 200}},
            {"&mark-w=200&mark-h=200&mark-fit=scale", {995, 595, 200, 200}},
            {"&mark-w=400&mark-fit=max", {1095, 745, 100, 50}},
            {"&mark-w=0.25", {897, 646, 298, 149}},
            {"&mark-w=0.5&mark-pad=0", {600, 500, 600, 300}},
            {"&mark-w=0.5&mark-pad=100", {600, 450, 500, 250}},
            {"&mark-h=0.25", {799, 597, 396, 198}}
          ] do
        assert {query, box(@mark <> query)} == {query, expected}
      end

      # imgix scales the 100×50 mark to 595×298, libvips to 595×297.
      assert {302, 251, 595, height} = box(@mark <> "&mark-w=0.5&mark-align=middle,center")
      assert height in 297..298
    end

    test "mark-scale is a percentage of the base width less one pad" do
      for {query, expected} <- [
            {"&mark-scale=50", {597, 496, 598, 299}},
            {"&mark-scale=50&mark-pad=0", {600, 500, 600, 300}},
            {"&mark-scale=50&mark-pad=100", {550, 425, 550, 275}},
            {"&mark-scale=50&mark-pad=100&mark-align=top,left", {100, 100, 550, 275}},
            {"&mark-scale=25&mark-pad=0", {900, 650, 300, 150}},
            {"&mark-w=200&mark-scale=50", {995, 695, 200, 100}}
          ] do
        assert {query, box(@mark <> query)} == {query, expected}
      end
    end

    test "mark-rot turns the mark counter-clockwise, padded on its rotated bounds" do
      assert box(@mark <> "&mark-rot=90") == {1145, 695, 50, 100}
      # imgix's rotated bounds are 106×106 at (1089, 689); libvips's are
      # within a pixel.
      assert {1089, y, 106, height} = box(@mark <> "&mark-rot=45")
      assert y in 689..690 and height in 105..106
    end
  end

  describe "tiles, opacity, gates and layers, measured on imgix (2026-12-11)" do
    test "mark-tile=grid tiles mark-pad apart, from left of the base and flush with its bottom" do
      {columns, rows} = render(@mark <> "&mark-tile=grid")
      assert Enum.take(columns, 3) == [{0, 95}, {100, 100}, {205, 100}]
      assert List.last(columns) == {1150, 45} and length(columns) == 12
      assert Enum.take(rows, 3) == [{5, 25}, {35, 50}, {90, 50}]
      assert List.last(rows) == {750, 50} and length(rows) == 15

      {columns, rows} = render(@mark <> "&mark-tile=grid&mark-pad=40")
      assert Enum.take(columns, 3) == [{0, 60}, {100, 100}, {240, 100}]
      assert List.last(columns) == {1080, 80}
      assert Enum.take(rows, 2) == [{40, 40}, {120, 50}]
      assert List.last(rows) == {750, 50}

      {columns, rows} = render(@mark <> "&mark-tile=grid&mark-w=130&mark-pad=10")
      assert Enum.take(columns, 3) == [{0, 120}, {130, 130}, {270, 130}]
      assert List.last(columns) == {1110, 80} and length(columns) == 9
      assert Enum.take(rows, 3) == [{10, 40}, {60, 65}, {135, 65}]
      assert List.last(rows) == {735, 65} and length(rows) == 11

      assert render(@mark <> "&mark-tile=grid&mark-pad=0") == {[{0, 1200}], [{0, 800}]}
    end

    test "mark-alpha fades the mark" do
      assert {:ok, %{operations: [_resize, %Operations.Draw{layers: [%{opacity: 0.5}]}]}} =
               Options.parse("w=1200&" <> @mark <> "&mark-alpha=50")
    end

    test "mark-if-min-width and mark-if-min-height draw only on a base that large" do
      assert box(@mark <> "&mark-if-min-width=1500") == :none
      assert box(@mark <> "&mark-if-min-width=1000") == {1095, 745, 100, 50}
      assert box(@mark <> "&mark-if-min-height=900") == :none
    end

    test "mark[1] to mark[3] are further layers, each with its own styles" do
      query =
        @mark <> "&mark%5B1%5D=https%3A%2F%2Fexample.com%2Fmark.png&mark-align%5B1%5D=top,left"

      assert render(query) == {[{5, 100}, {1095, 100}], [{5, 50}, {745, 50}]}
    end
  end

  describe "parsing" do
    test "mark-base prefixes a relative mark" do
      assert {:ok, [layer], %{}} =
               Watermark.layers(%{
                 "mark" => "logo.png",
                 "mark-base" => "https://assets.example.com/"
               })

      assert layer.source == elem(Image.Plug.Source.url("https://assets.example.com/logo.png"), 1)
    end

    test "styles without a mark draw nothing, and other keys are left alone" do
      assert {:ok, [], %{"w" => "100", "mark-fm" => "png"}} =
               Watermark.layers(%{"w" => "100", "mark-w[1]" => "200", "mark-fm" => "png"})
    end

    test "invalid values are refused" do
      for {key, value} <- [
            {"mark-w", "0"},
            {"mark-w", "1.5"},
            {"mark-pad", "-1"},
            {"mark-x", "1.5"},
            {"mark-alpha", "101"},
            {"mark-fit", "fill"},
            {"mark-tile", "random"},
            {"mark-align", "top,diagonal"},
            {"mark-anchor", "2,2,2"},
            {"mark-if-min-width", "wide"}
          ] do
        assert {:error, %Error{tag: :invalid_option, details: %{key: ^key}}} =
                 Watermark.layers(%{"mark" => "https://example.com/m.png", key => value})
      end
    end
  end
end
