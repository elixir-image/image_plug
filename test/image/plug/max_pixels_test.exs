defmodule Image.Plug.MaxPixelsTest do
  use ExUnit.Case, async: true
  import Plug.Test

  alias Image.Plug.Provider

  @fixtures Path.expand("../../fixtures/images", __DIR__)

  # landscape.jpg is 1000x666 (666_000 pixels). Every request below
  # asks for at least 9_000_000.
  @limit 1_000_000

  @providers [
    {Provider.Cloudflare, "/cdn-cgi/image/width=3000,height=3000,fit=contain/landscape.jpg",
     "/cdn-cgi/image/width=3000,height=3000,fit=pad/landscape.jpg"},
    {Provider.Imgix, "/landscape.jpg?w=3000&h=3000", "/landscape.jpg?w=3000&h=3000&fit=fill"},
    {Provider.ImageKit, "/tr:w-3000,h-3000/landscape.jpg",
     "/tr:w-3000,h-3000,cm-pad_resize/landscape.jpg"},
    {Provider.Cloudinary, "/demo/image/upload/w_3000,h_3000/landscape.jpg",
     "/demo/image/upload/w_3000,h_3000,c_pad/landscape.jpg"}
  ]

  defp call(path, provider, extra \\ []) do
    options =
      [
        provider: {provider, []},
        source_resolver: {Image.Plug.SourceResolver.File, root: @fixtures},
        max_pixels: @limit,
        on_error: :status_text
      ]
      |> Keyword.merge(extra)
      |> Image.Plug.init()

    :get
    |> conn(path)
    |> Image.Plug.call(options)
  end

  defp error_tag(conn) do
    conn
    |> Plug.Conn.get_resp_header("x-image-plug-error")
    |> List.first()
  end

  describe ":max_pixels" do
    for {provider, resize_path, pad_path} <- @providers do
      @provider provider
      @resize_path resize_path
      @pad_path pad_path

      test "#{inspect(provider)} refuses an oversized resize with a 413" do
        conn = call(@resize_path, @provider)

        assert conn.status == 413
        assert error_tag(conn) == "output_too_large"
      end

      test "#{inspect(provider)} refuses an oversized pad with a 413" do
        conn = call(@pad_path, @provider)

        assert conn.status == 413
        assert error_tag(conn) == "output_too_large"
      end
    end

    test "serves a resize within the limit" do
      conn = call("/cdn-cgi/image/width=1200,format=jpeg/landscape.jpg", Provider.Cloudflare)

      assert conn.status == 200
    end

    test "refuses with a 413 even under policies that would answer 200" do
      for policy <- [:fallback_to_source, :render_error_image] do
        conn =
          call(
            "/cdn-cgi/image/width=3000,height=3000,fit=contain/landscape.jpg",
            Provider.Cloudflare,
            on_error: policy
          )

        assert conn.status == 413
        assert error_tag(conn) == "output_too_large"
        assert Plug.Conn.get_resp_header(conn, "content-type") == ["text/plain; charset=utf-8"]
      end
    end
  end

  describe ":max_source_pixels" do
    test "refuses a source over the limit with a 413" do
      conn =
        call("/cdn-cgi/image/width=100/landscape.jpg", Provider.Cloudflare,
          max_source_pixels: 500_000,
          on_error: :fallback_to_source
        )

      assert conn.status == 413
      assert error_tag(conn) == "source_too_large"
    end

    test "serves a source within the limit" do
      conn =
        call("/cdn-cgi/image/width=100,format=jpeg/landscape.jpg", Provider.Cloudflare,
          max_source_pixels: 666_000
        )

      assert conn.status == 200
    end

    test "rejects a limit that is not a positive integer at init" do
      assert_raise ArgumentError, ~r/:max_source_pixels must be a positive integer/, fn ->
        call("/x.jpg", Provider.Cloudflare, max_source_pixels: 0)
      end

      assert_raise ArgumentError, ~r/:max_pixels must be a positive integer/, fn ->
        call("/x.jpg", Provider.Cloudflare, max_pixels: "big")
      end
    end
  end
end
