defmodule Image.Plug.DerivativeCacheTest do
  use ExUnit.Case, async: true
  import Plug.Test

  alias Image.Plug.Renderer

  @fixtures Path.expand("../../fixtures/images", __DIR__)

  @path "/cdn-cgi/image/width=100,format=webp/sample.jpg"

  # A rendering version no running system has: the libraries before an upgrade.
  @before_upgrade "image_plug=0.0.0;image=0.0.0;vix=0.0.0;image_vision=none;libvips=0.0.0"

  @moduletag :tmp_dir

  # Serves `:path` sources from the root, and answers every `:url`
  # source (a `draw=` overlay) with `overlay.png` from the root, so a
  # test can replace the overlay file.
  defmodule OverlayResolver do
    @behaviour Image.Plug.SourceResolver

    alias Image.Plug.SourceResolver.File, as: FileResolver

    @impl true
    def load(source, options) do
      FileResolver.load(as_file(source), options)
    end

    @impl true
    def etag_seed(source, options) do
      FileResolver.etag_seed(as_file(source), options)
    end

    defp as_file(%Image.Plug.Source{kind: :url}) do
      {:ok, source} = Image.Plug.Source.path("/overlay.png")
      source
    end

    defp as_file(source) do
      source
    end
  end

  # The same, without `etag_seed/2`: the plug identifies an overlay by
  # loading it.
  defmodule LoadOnlyOverlayResolver do
    @behaviour Image.Plug.SourceResolver

    @impl true
    def load(source, options) do
      OverlayResolver.load(source, options)
    end
  end

  setup %{tmp_dir: tmp_dir} do
    root = Path.join(tmp_dir, "root")
    cache_dir = Path.join(tmp_dir, "cache")
    File.mkdir_p!(root)
    File.cp!(Path.join(@fixtures, "sample.jpg"), Path.join(root, "sample.jpg"))
    %{root: root, cache_dir: cache_dir}
  end

  defp call(path, context, extra \\ [], headers \\ []) do
    options =
      [
        provider: {Image.Plug.Provider.Cloudflare, []},
        source_resolver: {Image.Plug.SourceResolver.File, root: context.root},
        derivative_cache: {Image.Plug.DerivativeCache.File, dir: context.cache_dir},
        on_error: :status_text
      ]
      |> Keyword.merge(extra)
      |> Image.Plug.init()

    conn = conn(:get, path)

    # Cloudflare encodes a WebP only for a request that accepts it.
    [{"accept", "image/webp,*/*"} | headers]
    |> Enum.reduce(conn, fn {name, value}, acc -> Plug.Conn.put_req_header(acc, name, value) end)
    |> Image.Plug.call(options)
  end

  # A renderer that loads sources and never renders: the test holds its
  # only slot, so a render gets a 503.
  defp full_renderer do
    name = :"full_renderer_#{System.unique_integer([:positive])}"
    start_supervised!({Renderer, name: name, max_concurrency: 1})

    :granted =
      name
      |> Renderer.limiter()
      |> Renderer.Limiter.acquire()

    name
  end

  defp header(conn, name) do
    conn
    |> Plug.Conn.get_resp_header(name)
    |> List.first()
  end

  # The ETag, and so the cache key, that `path` gets under the given
  # rendering version (see `Image.Plug.Cache.compute/4`).
  defp key_for(path, format, context, options) do
    {:ok, {:pipeline, pipeline, source}} =
      Image.Plug.Provider.Cloudflare.parse(conn(:get, path), [])

    {:ok, normalised} = Image.Plug.Pipeline.Normaliser.normalise(pipeline)
    {:ok, _image, meta} = Image.Plug.SourceResolver.File.load(source, root: context.root)

    Image.Plug.Cache.compute(meta, normalised, format, options).etag
  end

  defp seed(key, body, context) do
    entry = %{content_type: "image/webp", headers: []}
    :ok = Image.Plug.DerivativeCache.File.put(key, body, entry, dir: context.cache_dir)
  end

  defp entries(cache_dir) do
    Path.wildcard(Path.join([cache_dir, "*", "*.meta"]))
  end

  # The entry is written by the render task after the response, so the
  # test waits for it.
  defp await_entries(cache_dir, count, attempts \\ 100) do
    cond do
      length(entries(cache_dir)) >= count ->
        :ok

      attempts == 0 ->
        flunk("expected #{count} cache entries, found #{length(entries(cache_dir))}")

      true ->
        Process.sleep(10) && await_entries(cache_dir, count, attempts - 1)
    end
  end

  test "renders a miss, stores it, and answers the repeat from the cache", context do
    miss = call(@path, context)

    assert miss.status == 200
    assert header(miss, "x-image-plug-cache") == "miss"
    await_entries(context.cache_dir, 1)

    # A 200 here shows that the hit was not rendered.
    hit = call(@path, context, renderer: full_renderer())

    assert hit.status == 200
    assert header(hit, "x-image-plug-cache") == "hit"
    assert header(hit, "content-type") == "image/webp"
    assert header(hit, "etag") == header(miss, "etag")
    assert hit.resp_body == miss.resp_body
  end

  test "keeps a separate entry per negotiated format", context do
    path = "/cdn-cgi/image/width=100,format=auto/sample.jpg"

    webp = call(path, context, [], [{"accept", "image/webp"}])
    jpeg = call(path, context, [], [{"accept", "*/*"}])

    assert header(webp, "content-type") == "image/webp"
    assert header(jpeg, "content-type") == "image/jpeg"
    await_entries(context.cache_dir, 2)

    assert header(call(path, context, [], [{"accept", "image/webp"}]), "content-type") ==
             "image/webp"

    assert header(call(path, context, [], [{"accept", "*/*"}]), "content-type") == "image/jpeg"
  end

  test "stores nothing for an error response", context do
    inner = URI.encode("url(https://example.com/wm.png)", &URI.char_unreserved?/1)
    conn = call("/cdn-cgi/image/draw=#{inner},format=jpeg/sample.jpg", context)

    assert conn.status != 200
    Process.sleep(50)
    assert entries(context.cache_dir) == []
  end

  test "misses again once the source changes", context do
    assert header(call(@path, context), "x-image-plug-cache") == "miss"
    await_entries(context.cache_dir, 1)

    source = Path.join(context.root, "sample.jpg")
    File.cp!(Path.join(@fixtures, "landscape.jpg"), source)
    File.touch!(source, System.os_time(:second) + 60)

    assert header(call(@path, context), "x-image-plug-cache") == "miss"
  end

  test "answers from an entry stored under the current rendering version", context do
    key = key_for(@path, :webp, context, [])
    seed(key, "stored body", context)

    conn = call(@path, context, renderer: full_renderer())

    assert header(conn, "x-image-plug-cache") == "hit"
    assert header(conn, "etag") == ~s("#{key}")
    assert conn.resp_body == "stored body"
  end

  test "misses an entry stored under another rendering version", context do
    key = key_for(@path, :webp, context, rendering_version: @before_upgrade)
    seed(key, "stored body", context)

    conn = call(@path, context)

    assert conn.status == 200
    assert header(conn, "x-image-plug-cache") == "miss"
    assert header(conn, "etag") == ~s("#{key_for(@path, :webp, context, [])}")
    refute header(conn, "etag") == ~s("#{key}")
    refute conn.resp_body == "stored body"
  end

  test "answers an If-None-Match from another rendering version with the new body", context do
    stale = key_for(@path, :webp, context, rendering_version: @before_upgrade)

    conn = call(@path, context, [], [{"if-none-match", ~s("#{stale}")}])

    assert conn.status == 200
    refute header(conn, "etag") == stale
  end

  describe "a Draw overlay" do
    setup %{root: root} do
      File.cp!(Path.join(@fixtures, "watermark.png"), Path.join(root, "overlay.png"))
      inner = URI.encode("url(https://example.com/wm.png)", &URI.char_unreserved?/1)
      %{draw_path: "/cdn-cgi/image/width=100,format=webp,draw=#{inner}/sample.jpg"}
    end

    # Replaces the overlay with a different image and a later mtime.
    defp replace_overlay(context) do
      overlay = Path.join(context.root, "overlay.png")
      File.cp!(Path.join(@fixtures, "alpha.png"), overlay)
      File.touch!(overlay, System.os_time(:second) + 60)
    end

    for resolver <- [OverlayResolver, LoadOnlyOverlayResolver] do
      test "misses again once the overlay changes, with #{inspect(resolver)}", context do
        extra = [source_resolver: {unquote(resolver), root: context.root}]

        miss = call(context.draw_path, context, extra)
        assert miss.status == 200
        assert header(miss, "x-image-plug-cache") == "miss"
        await_entries(context.cache_dir, 1)

        assert header(call(context.draw_path, context, extra), "x-image-plug-cache") == "hit"

        replace_overlay(context)
        changed = call(context.draw_path, context, extra)

        assert changed.status == 200
        assert header(changed, "x-image-plug-cache") == "miss"
        refute header(changed, "etag") == header(miss, "etag")
        refute changed.resp_body == miss.resp_body
      end
    end

    # The ETag once covered only the first seven overlays, so the second
    # URL was answered with the first one's image.
    test "gives URLs that differ in the last of many overlays their own entries", context do
      extra = [source_resolver: {OverlayResolver, root: context.root}]
      first = call(many_overlays_path(5), context, extra)
      assert first.status == 200
      await_entries(context.cache_dir, 1)

      second = call(many_overlays_path(100), context, extra)

      assert header(second, "x-image-plug-cache") == "miss"
      refute header(second, "etag") == header(first, "etag")
      refute second.resp_body == first.resp_body
    end

    defp many_overlays_path(last_top) do
      draws =
        Enum.map_join(List.duplicate(1, 9) ++ [last_top], ",", fn top ->
          overlay = "url(https://example.com/wm.png);width=40;left=1;top=#{top}"
          "draw=" <> URI.encode(overlay, &URI.char_unreserved?/1)
        end)

      "/cdn-cgi/image/width=200,format=webp,#{draws}/sample.jpg"
    end

    test "answers an If-None-Match from before the overlay changed with the new body", context do
      extra = [source_resolver: {OverlayResolver, root: context.root}]
      stale = header(call(context.draw_path, context, extra), "etag")

      replace_overlay(context)
      conn = call(context.draw_path, context, extra, [{"if-none-match", stale}])

      assert conn.status == 200
      refute header(conn, "etag") == stale
    end

    test "answers an unchanged overlay's If-None-Match with 304", context do
      extra = [source_resolver: {OverlayResolver, root: context.root}]
      etag = header(call(context.draw_path, context, extra), "etag")

      assert call(context.draw_path, context, extra, [{"if-none-match", etag}]).status == 304
    end

    test "answers a missing overlay as a render failure would", context do
      File.rm!(Path.join(context.root, "overlay.png"))
      extra = [source_resolver: {OverlayResolver, root: context.root}]

      conn = call(context.draw_path, context, extra)

      assert conn.status == 404
      assert entries(context.cache_dir) == []
    end
  end

  test "still answers a matching If-None-Match with 304", context do
    etag = header(call(@path, context), "etag")
    await_entries(context.cache_dir, 1)

    conn = call(@path, context, [], [{"if-none-match", etag}])
    assert conn.status == 304
  end

  test "sends no cache header when no cache is configured", context do
    conn = call(@path, context, derivative_cache: nil)

    assert conn.status == 200
    assert is_nil(header(conn, "x-image-plug-cache"))
  end

  test "rejects a :derivative_cache that is not a cache at init", context do
    assert_raise ArgumentError, ~r/must implement Image.Plug.DerivativeCache/, fn ->
      call(@path, context, derivative_cache: String)
    end
  end
end
