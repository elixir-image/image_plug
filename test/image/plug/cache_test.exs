defmodule Image.Plug.CacheTest do
  use ExUnit.Case, async: true

  alias Image.Plug.Cache
  alias Image.Plug.Pipeline
  alias Image.Plug.Pipeline.Operations

  doctest Image.Plug.Cache

  @meta %{etag_seed: "/var/lib/uploads/sample.jpg|1024|1765400000"}

  defp pipeline(width) do
    Pipeline.new(provider: Image.Plug.Provider.Cloudflare)
    |> Pipeline.append(%Operations.Resize{width: width})
    |> Pipeline.put_output(%Operations.Format{type: :webp, quality: 80})
  end

  describe "rendering_version/0" do
    test "names image_plug, image, vix, image_vision and libvips in that order" do
      version = Cache.rendering_version()

      assert version =~
               ~r/\Aimage_plug=[^;]+;image=[^;]+;vix=[^;]+;image_vision=[^;]+;libvips=[^;]+\z/
    end

    test "carries the loaded versions" do
      version = Cache.rendering_version()
      image = List.to_string(Application.spec(:image, :vsn))
      vix = List.to_string(Application.spec(:vix, :vsn))

      assert version =~ "image_plug=#{Mix.Project.config()[:version]};"
      assert version =~ ";image=#{image};"
      assert version =~ ";vix=#{vix};"
      assert String.ends_with?(version, ";libvips=#{Vix.Vips.version()}")
    end

    # image_vision is an optional dependency: its version when it is
    # available to load, `none` when it is not.
    test "names image_vision by its version, or none when it is absent" do
      _ = Application.load(:image_vision)
      version = Application.spec(:image_vision, :vsn)

      expected =
        if is_nil(version) do
          "none"
        else
          List.to_string(version)
        end

      assert Cache.rendering_version() =~ ";image_vision=#{expected};"
    end

    test "is the same on every call" do
      assert Cache.rendering_version() == Cache.rendering_version()
    end
  end

  describe "fingerprint/1" do
    defp drawing(layers) do
      Pipeline.new()
      |> Pipeline.append(%Operations.Draw{layers: layers})
      |> Cache.fingerprint()
    end

    defp layer(ref, top) do
      {:ok, source} = Image.Plug.Source.path(ref)
      %Operations.Draw.Layer{source: source, position: {:offset, [top: top]}}
    end

    # `inspect/2` leaves out what comes after 50 items, which eight layers
    # reach, and the end of a long string, unless told not to.
    test "covers every overlay, however many there are" do
      for count <- [1, 2, 7, 8, 9, 60, 500] do
        before = for n <- 2..count//1, do: layer("/a.png", n)
        base = drawing(before ++ [layer("/a.png", 1)])

        refute {count, drawing(before ++ [layer("/a.png", 2)])} == {count, base}
        refute {count, drawing(before ++ [layer("/b.png", 1)])} == {count, base}
        refute {count, drawing(before)} == {count, base}
        assert {count, drawing(before ++ [layer("/a.png", 1)])} == {count, base}
      end
    end

    test "covers the whole of a long value" do
      long = "/" <> String.duplicate("a", 10_000)

      refute drawing([layer(long <> "1.png", 1)]) == drawing([layer(long <> "2.png", 1)])
    end
  end

  describe "compute/4" do
    test "Cache-Control: the resolver's own, then immutable for an immutable source, then the default" do
      pipeline = Image.Plug.Pipeline.new(provider: Image.Plug.Provider.Cloudflare)

      control = fn meta ->
        Cache.compute(Map.put(meta, :etag_seed, "a"), pipeline, :jpeg).cache_control
      end

      assert control.(%{}) == "public, max-age=3600, stale-while-revalidate=86400"

      assert control.(%{immutable?: false}) ==
               "public, max-age=3600, stale-while-revalidate=86400"

      assert control.(%{immutable?: true}) == "public, max-age=31536000, immutable"

      assert control.(%{immutable?: true, cache_control: "private, max-age=60"}) ==
               "private, max-age=60"
    end

    test "gives the same ETag for the same inputs" do
      first = Cache.compute(@meta, pipeline(100), :webp)
      second = Cache.compute(@meta, pipeline(100), :webp)

      assert first.etag == second.etag
    end

    test "uses rendering_version/0 by default" do
      default = Cache.compute(@meta, pipeline(100), :webp)

      explicit =
        Cache.compute(@meta, pipeline(100), :webp, rendering_version: Cache.rendering_version())

      assert default.etag == explicit.etag
    end

    test "gives a different ETag when the rendering version differs" do
      before_upgrade =
        Cache.compute(@meta, pipeline(100), :webp,
          rendering_version:
            "image_plug=0.4.0;image=1.0.0;vix=0.44.1;image_vision=none;libvips=8.18.8"
        )

      after_upgrade =
        Cache.compute(@meta, pipeline(100), :webp,
          rendering_version:
            "image_plug=0.4.1;image=1.0.0;vix=0.44.1;image_vision=none;libvips=8.18.8"
        )

      refute before_upgrade.etag == after_upgrade.etag
    end

    test "gives a different ETag for each library whose version changes" do
      base = "image_plug=0.4.1;image=1.0.0;vix=0.44.1;image_vision=none;libvips=8.18.8"

      changed = [
        "image_plug=0.4.2;image=1.0.0;vix=0.44.1;image_vision=none;libvips=8.18.8",
        "image_plug=0.4.1;image=1.0.1;vix=0.44.1;image_vision=none;libvips=8.18.8",
        "image_plug=0.4.1;image=1.0.0;vix=0.45.0;image_vision=none;libvips=8.18.8",
        "image_plug=0.4.1;image=1.0.0;vix=0.44.1;image_vision=0.5.0;libvips=8.18.8",
        "image_plug=0.4.1;image=1.0.0;vix=0.44.1;image_vision=none;libvips=8.18.9"
      ]

      base_etag = Cache.compute(@meta, pipeline(100), :webp, rendering_version: base).etag

      etags =
        Enum.map(changed, fn version ->
          Cache.compute(@meta, pipeline(100), :webp, rendering_version: version).etag
        end)

      assert Enum.uniq([base_etag | etags]) == [base_etag | etags]
    end

    test "still gives a different ETag for a different source, pipeline or format" do
      etag = Cache.compute(@meta, pipeline(100), :webp).etag

      refute Cache.compute(%{etag_seed: "other"}, pipeline(100), :webp).etag == etag
      refute Cache.compute(@meta, pipeline(200), :webp).etag == etag
      refute Cache.compute(@meta, pipeline(100), :avif).etag == etag
    end

    test "gives the same ETag with no :layer_seeds as with an empty list" do
      assert Cache.compute(@meta, pipeline(100), :webp).etag ==
               Cache.compute(@meta, pipeline(100), :webp, layer_seeds: []).etag
    end

    test "gives a different ETag when an overlay seed differs" do
      before_change = Cache.compute(@meta, pipeline(100), :webp, layer_seeds: ["overlay|1|1"])
      after_change = Cache.compute(@meta, pipeline(100), :webp, layer_seeds: ["overlay|2|2"])
      without = Cache.compute(@meta, pipeline(100), :webp)

      refute before_change.etag == after_change.etag
      refute before_change.etag == without.etag
    end

    test "gives a different ETag when overlay seeds change order" do
      forward = Cache.compute(@meta, pipeline(100), :webp, layer_seeds: ["a", "b"])
      reverse = Cache.compute(@meta, pipeline(100), :webp, layer_seeds: ["b", "a"])

      refute forward.etag == reverse.etag
    end

    test "gives an ETag of URL-safe characters only" do
      assert Cache.compute(@meta, pipeline(100), :webp).etag =~ ~r/\A[A-Za-z0-9_-]+\z/
    end
  end
end
