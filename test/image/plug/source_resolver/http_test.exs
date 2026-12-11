defmodule Image.Plug.SourceResolver.HTTPTest do
  use ExUnit.Case, async: false

  alias Image.Plug.{Error, Source}
  alias Image.Plug.SourceResolver.HTTP

  @fixture Path.expand("../../../fixtures/images/sample.jpg", __DIR__)

  setup do
    bypass = Bypass.open()
    %{bypass: bypass, port: bypass.port}
  end

  test "streams a JPEG from the configured host", %{bypass: bypass, port: port} do
    bytes = File.read!(@fixture)

    Bypass.expect_once(bypass, "GET", "/sample.jpg", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("image/jpeg")
      |> Plug.Conn.resp(200, bytes)
    end)

    {:ok, source} = Source.url("http://localhost:#{port}/sample.jpg")

    assert {:ok, image, meta} =
             HTTP.load(source, allowed_hosts: ["localhost"])

    assert match?(%Vix.Vips.Image{}, image)
    assert meta.content_type == "image/jpeg"
    assert is_binary(meta.etag_seed)
  end

  test "rejects hosts not on the allow-list", %{port: port} do
    {:ok, source} = Source.url("http://localhost:#{port}/sample.jpg")

    assert {:error, %Error{tag: :invalid_option}} =
             HTTP.load(source, allowed_hosts: ["other.example"])
  end

  describe "the seed load/2 returns" do
    test "is the URL alone when the upstream sends no validators", %{bypass: bypass, port: port} do
      url = "http://localhost:#{port}/sample.jpg"
      serve(bypass, "GET", [])

      assert load_seed(url) == :crypto.hash(:sha256, url)
    end

    test "follows the upstream ETag", %{bypass: bypass, port: port} do
      url = "http://localhost:#{port}/sample.jpg"
      serve(bypass, "GET", [{"etag", ~s("v1")}])
      first = load_seed(url)

      serve(bypass, "GET", [{"etag", ~s("v1")}])
      assert load_seed(url) == first

      serve(bypass, "GET", [{"etag", ~s("v2")}])
      second = load_seed(url)

      refute first == second
      refute first == :crypto.hash(:sha256, url)
    end

    test "follows Last-Modified when there is no ETag", %{bypass: bypass, port: port} do
      url = "http://localhost:#{port}/sample.jpg"
      serve(bypass, "GET", [{"last-modified", "Wed, 09 Dec 2026 10:00:00 GMT"}])
      first = load_seed(url)

      serve(bypass, "GET", [{"last-modified", "Thu, 10 Dec 2026 10:00:00 GMT"}])

      refute load_seed(url) == first
      refute first == :crypto.hash(:sha256, url)
    end

    test "prefers the ETag to Last-Modified", %{bypass: bypass, port: port} do
      url = "http://localhost:#{port}/sample.jpg"

      serve(bypass, "GET", [
        {"etag", ~s("v1")},
        {"last-modified", "Wed, 09 Dec 2026 10:00:00 GMT"}
      ])

      first = load_seed(url)

      serve(bypass, "GET", [
        {"etag", ~s("v1")},
        {"last-modified", "Thu, 10 Dec 2026 10:00:00 GMT"}
      ])

      assert load_seed(url) == first
    end

    test "differs between URLs with the same ETag", %{bypass: bypass, port: port} do
      serve(bypass, "GET", [{"etag", ~s("v1")}])
      first = load_seed("http://localhost:#{port}/sample.jpg")

      Bypass.expect_once(bypass, "GET", "/other.jpg", fn conn ->
        conn
        |> Plug.Conn.put_resp_header("etag", ~s("v1"))
        |> Plug.Conn.put_resp_content_type("image/jpeg")
        |> Plug.Conn.resp(200, File.read!(@fixture))
      end)

      refute load_seed("http://localhost:#{port}/other.jpg") == first
    end
  end

  describe "etag_seed/2" do
    test "matches load/2's seed for the same upstream validators", %{bypass: bypass, port: port} do
      url = "http://localhost:#{port}/sample.jpg"
      {:ok, source} = Source.url(url)
      headers = [{"etag", ~s("v1")}]

      serve(bypass, "GET", headers)
      serve(bypass, "HEAD", headers)

      assert HTTP.etag_seed(source, allowed_hosts: ["localhost"]) == {:ok, load_seed(url)}
    end

    test "follows the upstream ETag from a HEAD", %{bypass: bypass, port: port} do
      {:ok, source} = Source.url("http://localhost:#{port}/sample.jpg")

      serve(bypass, "HEAD", [{"etag", ~s("v1")}])
      {:ok, first} = HTTP.etag_seed(source, allowed_hosts: ["localhost"])

      serve(bypass, "HEAD", [{"etag", ~s("v2")}])
      {:ok, second} = HTTP.etag_seed(source, allowed_hosts: ["localhost"])

      refute first == second
    end

    test "falls back to the URL when the HEAD is refused", %{bypass: bypass, port: port} do
      url = "http://localhost:#{port}/sample.jpg"
      {:ok, source} = Source.url(url)

      Bypass.expect_once(bypass, "HEAD", "/sample.jpg", fn conn ->
        Plug.Conn.resp(conn, 403, "")
      end)

      assert HTTP.etag_seed(source, allowed_hosts: ["localhost"]) ==
               {:ok, :crypto.hash(:sha256, url)}
    end

    test "falls back to the URL when the upstream is down", %{bypass: bypass, port: port} do
      url = "http://localhost:#{port}/sample.jpg"
      {:ok, source} = Source.url(url)
      Bypass.down(bypass)

      assert HTTP.etag_seed(source, allowed_hosts: ["localhost"]) ==
               {:ok, :crypto.hash(:sha256, url)}
    end

    test "rejects hosts not on the allow-list", %{port: port} do
      {:ok, source} = Source.url("http://localhost:#{port}/sample.jpg")

      assert {:error, %Error{tag: :invalid_option}} =
               HTTP.etag_seed(source, allowed_hosts: ["other.example"])
    end

    test "rejects non-:url sources" do
      hosted = Source.hosted("acct", "id")

      assert {:error, %Error{tag: :invalid_option, details: %{got_kind: :hosted}}} =
               HTTP.etag_seed(hosted, allowed_hosts: :any)
    end
  end

  test "rejects non-:url sources" do
    hosted = Source.hosted("acct", "id")

    assert {:error, %Error{tag: :invalid_option, details: %{got_kind: :hosted}}} =
             HTTP.load(hosted, allowed_hosts: :any)
  end

  test "surfaces a fetch error when the upstream is down", %{bypass: bypass, port: port} do
    Bypass.down(bypass)

    {:ok, source} = Source.url("http://localhost:#{port}/sample.jpg")

    assert {:error, %Error{tag: :source_fetch_error}} =
             HTTP.load(source, allowed_hosts: :any)
  end

  defp serve(bypass, method, headers) do
    bytes = File.read!(@fixture)

    Bypass.expect_once(bypass, method, "/sample.jpg", fn conn ->
      headers
      |> Enum.reduce(conn, fn {name, value}, conn ->
        Plug.Conn.put_resp_header(conn, name, value)
      end)
      |> Plug.Conn.put_resp_content_type("image/jpeg")
      |> Plug.Conn.resp(200, bytes)
    end)
  end

  defp load_seed(url) do
    {:ok, source} = Source.url(url)
    {:ok, _image, meta} = HTTP.load(source, allowed_hosts: ["localhost"])
    meta.etag_seed
  end

  describe ":allowed_formats" do
    @svg ~s(<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"></svg>)

    defp serve_svg(bypass) do
      Bypass.expect_once(bypass, "GET", "/photo.jpg", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("image/jpeg")
        |> Plug.Conn.resp(200, @svg)
      end)
    end

    test "refuses an SVG under the default allow-list, whatever the URL says",
         %{bypass: bypass, port: port} do
      serve_svg(bypass)
      {:ok, source} = Source.url("http://localhost:#{port}/photo.jpg")

      assert {:error, %Error{tag: :unsupported_source_format, details: %{format: :svg}}} =
               HTTP.load(source, allowed_hosts: ["localhost"])
    end

    test "serves an SVG when the host allows it", %{bypass: bypass, port: port} do
      serve_svg(bypass)
      {:ok, source} = Source.url("http://localhost:#{port}/photo.jpg")

      assert {:ok, _image, %{content_type: "image/svg+xml"}} =
               HTTP.load(source, allowed_hosts: ["localhost"], allowed_formats: [:svg])
    end
  end
end
