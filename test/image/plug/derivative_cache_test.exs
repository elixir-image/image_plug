defmodule Image.Plug.DerivativeCacheTest do
  use ExUnit.Case, async: true
  import Plug.Test

  @fixtures Path.expand("../../fixtures/images", __DIR__)

  @moduletag :tmp_dir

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

    headers
    |> Enum.reduce(conn, fn {name, value}, acc -> Plug.Conn.put_req_header(acc, name, value) end)
    |> Image.Plug.call(options)
  end

  defp header(conn, name) do
    conn
    |> Plug.Conn.get_resp_header(name)
    |> List.first()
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

  @path "/cdn-cgi/image/width=100,format=webp/sample.jpg"

  test "renders a miss, stores it, and answers the repeat from the cache", context do
    miss = call(@path, context)

    assert miss.status == 200
    assert header(miss, "x-image-plug-cache") == "miss"
    await_entries(context.cache_dir, 1)

    # A renderer that is not running would fail any render, so a 200
    # here shows the hit did not touch libvips.
    hit = call(@path, context, renderer: :not_running)

    assert hit.status == 200
    assert header(hit, "x-image-plug-cache") == "hit"
    assert header(hit, "content-type") == "image/webp"
    assert header(hit, "etag") == header(miss, "etag")
    assert hit.resp_body == miss.resp_body
  end

  test "keeps a separate entry per negotiated format", context do
    path = "/cdn-cgi/image/width=100,format=auto/sample.jpg"

    webp = call(path, context, [], [{"accept", "image/webp"}])
    jpeg = call(path, context)

    assert header(webp, "content-type") == "image/webp"
    assert header(jpeg, "content-type") == "image/jpeg"
    await_entries(context.cache_dir, 2)

    assert header(call(path, context, [], [{"accept", "image/webp"}]), "content-type") ==
             "image/webp"

    assert header(call(path, context), "content-type") == "image/jpeg"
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
