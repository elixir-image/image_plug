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

  describe "etag_seed/2" do
    test "returns the seed load/2 puts in its meta, without fetching", %{
      bypass: bypass,
      port: port
    } do
      bytes = File.read!(@fixture)

      Bypass.expect_once(bypass, "GET", "/sample.jpg", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("image/jpeg")
        |> Plug.Conn.resp(200, bytes)
      end)

      {:ok, source} = Source.url("http://localhost:#{port}/sample.jpg")
      {:ok, _image, meta} = HTTP.load(source, allowed_hosts: ["localhost"])

      # Bypass allows the one GET above, so a fetch here would fail it.
      assert HTTP.etag_seed(source, allowed_hosts: ["localhost"]) == {:ok, meta.etag_seed}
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
