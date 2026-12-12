defmodule Image.Plug.RenderLimitsTest do
  use ExUnit.Case, async: true
  import Plug.Test

  alias Image.Plug.Renderer

  @fixtures Path.expand("../../fixtures/images", __DIR__)

  # Serves `:path` sources from the fixtures. A `:url` source (a
  # `draw=` overlay) reports the process it was loaded in and then
  # takes `:delay` milliseconds, as a slow upstream would.
  defmodule SlowOverlayResolver do
    @behaviour Image.Plug.SourceResolver

    # A source cut short and read as it is encoded, so that the encode
    # fails part-way.
    @impl true
    def load(%Image.Plug.Source{kind: :path, ref: "/cut.jpg"}, options) do
      bytes = File.read!(Path.join(Keyword.fetch!(options, :root), "landscape.jpg"))
      most = binary_part(bytes, 0, div(byte_size(bytes) * 19, 20))
      stream = Stream.map([most], & &1)

      with {:ok, image} <- Image.open(stream, fail_on: :error, access: :sequential) do
        {:ok, image, %{content_type: "image/jpeg", etag_seed: "cut"}}
      end
    end

    def load(%Image.Plug.Source{kind: :path, ref: "/slow.jpg"}, options) do
      Process.sleep(Keyword.fetch!(options, :delay))
      {:error, Image.Plug.Error.new(:source_not_found, "no source")}
    end

    def load(%Image.Plug.Source{kind: :path, ref: "/raises.jpg"}, _options) do
      raise "the resolver is broken"
    end

    def load(%Image.Plug.Source{kind: :path} = source, options) do
      Image.Plug.SourceResolver.File.load(source, Keyword.take(options, [:root]))
    end

    def load(%Image.Plug.Source{kind: :url}, options) do
      send(Keyword.fetch!(options, :test), {:overlay_loaded_in, self()})
      Process.sleep(Keyword.fetch!(options, :delay))
      {:error, Image.Plug.Error.new(:source_not_found, "no overlay")}
    end

    # Identifies a source without loading it, so the slow load runs only
    # for a request that renders.
    @impl true
    def etag_seed(%Image.Plug.Source{kind: :path} = source, options) do
      Image.Plug.SourceResolver.File.etag_seed(source, Keyword.take(options, [:root]))
    end

    def etag_seed(%Image.Plug.Source{kind: :url, ref: "https://slow" <> _ = url}, options) do
      Process.sleep(Keyword.fetch!(options, :delay))
      {:ok, url}
    end

    def etag_seed(%Image.Plug.Source{kind: :url, ref: url}, _options) do
      {:ok, url}
    end
  end

  setup do
    renderer = :"render_limits_#{System.unique_integer([:positive])}"
    start_supervised!({Renderer, name: renderer, max_concurrency: 1})
    %{renderer: renderer}
  end

  defp call(path, renderer, extra) do
    {delay, extra} = Keyword.pop(extra, :delay, 1_000)

    options =
      [
        provider: {Image.Plug.Provider.Cloudflare, []},
        source_resolver: {SlowOverlayResolver, root: @fixtures, test: self(), delay: delay},
        renderer: renderer,
        on_error: :status_text
      ]
      |> Keyword.merge(extra)
      |> Image.Plug.init()

    :get
    |> conn(path)
    |> Image.Plug.call(options)
  end

  defp slow_path do
    inner = URI.encode("url(https://example.com/wm.png)", &URI.char_unreserved?/1)
    "/cdn-cgi/image/draw=#{inner},format=jpeg/sample.jpg"
  end

  defp error_tag(conn) do
    conn
    |> Plug.Conn.get_resp_header("x-image-plug-error")
    |> List.first()
  end

  test "loads outside the request process", %{renderer: renderer} do
    # A generous timeout: under load a short one can run out before
    # the load starts, and this test is about where it runs.
    call(slow_path(), renderer, request_timeout: 5_000, delay: 0)

    assert_received {:overlay_loaded_in, load_process}
    refute load_process == self()
  end

  test "answers 504 when a load outlives :request_timeout", %{renderer: renderer} do
    # Loading the overlay, identifying it, and loading the source.
    slow_seed = URI.encode("url(https://slow.example.com/wm.png)", &URI.char_unreserved?/1)

    for path <- [
          slow_path(),
          "/cdn-cgi/image/draw=#{slow_seed},format=jpeg/sample.jpg",
          "/cdn-cgi/image/width=50/slow.jpg"
        ] do
      started = System.monotonic_time(:millisecond)

      conn =
        call(path, renderer, delay: 5_000, request_timeout: 100, on_error: :fallback_to_source)

      assert {path, conn.status, error_tag(conn)} == {path, 504, "request_timeout"}
      assert System.monotonic_time(:millisecond) - started < 2_000
    end
  end

  test "answers 504 when the source of an info document is slow", %{renderer: renderer} do
    options = [
      provider: Image.Plug.Provider.IIIF,
      delay: 5_000,
      request_timeout: 100
    ]

    conn = call("/iiif/3/slow.jpg/info.json", renderer, options)
    assert {conn.status, error_tag(conn)} == {504, "request_timeout"}
  end

  test "answers a resolver that raises with a 500", %{renderer: renderer} do
    conn = call("/cdn-cgi/image/width=50/raises.jpg", renderer, [])

    assert {conn.status, error_tag(conn)} == {500, "internal"}
    refute conn.resp_body =~ "broken"
  end

  test "answers an encode that fails with an error, not an empty image", %{renderer: renderer} do
    for format <- ["webp", "avif"] do
      path = "/cdn-cgi/image/format=#{format}/cut.jpg"
      conn = call(path, renderer, request_timeout: 10_000)

      assert {format, conn.status, error_tag(conn)} == {format, 500, "pipeline_failed"}
      assert Plug.Conn.get_resp_header(conn, "etag") == []
    end
  end

  # The renderer has one slot.
  test "a slow overlay does not hold back other renders", %{renderer: renderer} do
    test = self()

    spawn_link(fn ->
      resolver = {SlowOverlayResolver, root: @fixtures, test: test, delay: 60_000}
      call(slow_path(), renderer, source_resolver: resolver, request_timeout: 60_000)
    end)

    assert_receive {:overlay_loaded_in, _process}, 5_000

    path = "/cdn-cgi/image/width=50,format=jpeg/sample.jpg"
    assert call(path, renderer, request_timeout: 5_000).status == 200
  end

  test "answers 503 with retry-after when no render slot frees in time", %{renderer: renderer} do
    test = self()
    path = "/cdn-cgi/image/width=50,format=jpeg/sample.jpg"

    # A first request loads the code on the request path, so the timed
    # request below spends its budget waiting for a slot rather than
    # loading modules (which, on a cold first run, took all 500 ms and
    # answered 504 before a slot was asked for).
    assert call(path, renderer, []).status == 200

    holder =
      spawn(fn ->
        Renderer.run(
          fn ->
            send(test, :holding)

            receive do
              :release -> {:ok, {:bytes, ""}, "image/png", []}
            end
          end,
          renderer: renderer,
          timeout: 5_000
        )
      end)

    assert_receive :holding

    # The slot is never freed, so any timeout ends in 503; it only has
    # to outlast the work before the render.
    conn = call(path, renderer, request_timeout: 2_000, on_error: :fallback_to_source)

    assert conn.status == 503
    assert error_tag(conn) == "overloaded"
    assert Plug.Conn.get_resp_header(conn, "retry-after") == ["1"]

    Process.exit(holder, :kill)
  end

  test "answers 500 when the configured renderer is not running" do
    conn = call("/cdn-cgi/image/width=50,format=jpeg/sample.jpg", :not_started, [])

    assert conn.status == 500
    assert error_tag(conn) == "internal"
  end

  test "rejects a malformed :renderer or :request_timeout at init" do
    assert_raise ArgumentError, ~r/:renderer must be/, fn ->
      call("/x.jpg", "renderer", [])
    end

    assert_raise ArgumentError, ~r/:request_timeout must be a positive integer/, fn ->
      call("/x.jpg", :any, request_timeout: 0)
    end
  end
end
