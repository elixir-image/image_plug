defmodule Image.Plug.RenderLimitsTest do
  use ExUnit.Case, async: true
  import Plug.Test

  alias Image.Plug.Renderer

  @fixtures Path.expand("../../fixtures/images", __DIR__)

  # Serves `:path` sources from the fixtures. A `:url` source (a
  # `draw=` overlay) reports the process it was loaded in and then
  # takes `:delay` milliseconds, which makes a render as slow as a test
  # needs.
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

    def load(%Image.Plug.Source{kind: :path} = source, options) do
      Image.Plug.SourceResolver.File.load(source, Keyword.take(options, [:root]))
    end

    def load(%Image.Plug.Source{kind: :url}, options) do
      send(Keyword.fetch!(options, :test), {:overlay_loaded_in, self()})
      Process.sleep(Keyword.fetch!(options, :delay))
      {:error, Image.Plug.Error.new(:source_not_found, "no overlay")}
    end

    # Identifies a source without loading it, so the slow load runs in
    # the render task.
    @impl true
    def etag_seed(%Image.Plug.Source{kind: :path} = source, options) do
      Image.Plug.SourceResolver.File.etag_seed(source, Keyword.take(options, [:root]))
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

  test "renders outside the request process", %{renderer: renderer} do
    # A generous timeout: under load a short one can run out before
    # the render starts, and this test is about where it runs.
    call(slow_path(), renderer, request_timeout: 5_000, delay: 0)

    assert_received {:overlay_loaded_in, render_process}
    refute render_process == self()
  end

  test "answers 504 when the render outlives :request_timeout", %{renderer: renderer} do
    conn = call(slow_path(), renderer, request_timeout: 100, on_error: :fallback_to_source)

    assert conn.status == 504
    assert error_tag(conn) == "request_timeout"
  end

  test "answers an encode that fails with an error, not an empty image", %{renderer: renderer} do
    for format <- ["webp", "avif"] do
      path = "/cdn-cgi/image/format=#{format}/cut.jpg"
      conn = call(path, renderer, request_timeout: 10_000)

      assert {format, conn.status, error_tag(conn)} == {format, 500, "pipeline_failed"}
      assert Plug.Conn.get_resp_header(conn, "etag") == []
    end
  end

  test "frees the slot of a timed-out render", %{renderer: renderer} do
    assert call(slow_path(), renderer, request_timeout: 100).status == 504

    conn =
      call("/cdn-cgi/image/width=50,format=jpeg/sample.jpg", renderer, request_timeout: 5_000)

    assert conn.status == 200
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
    conn = call(path, renderer, request_timeout: 500, on_error: :fallback_to_source)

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
