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

    # Scaled until it covers the box, the image would be 90090x60000 pixels,
    # which took libvips longer than a request is allowed. imgix scales a box
    # with a side past 16384 down to it, as the live CDN does.
    for {provider, path, size} <- [
          {Provider.Cloudflare,
           "/cdn-cgi/image/width=100,height=60000,fit=cover,format=png/landscape.jpg",
           {100, 60_000}},
          {Provider.Imgix, "/landscape.jpg?w=100&h=60000&fit=crop&fm=png", {27, 16_384}},
          {Provider.ImageKit, "/tr:w-100,h-60000,f-png/landscape.jpg", {100, 60_000}},
          {Provider.Cloudinary, "/demo/image/upload/w_100,h_60000,c_fill,f_png/landscape.jpg",
           {100, 60_000}}
        ] do
      test "#{inspect(provider)} crops a narrow box out of the image without scaling all of it" do
        options = [max_pixels: 25_000_000, request_timeout: 5_000]
        conn = call(unquote(path), unquote(provider), options)

        assert conn.status == 200
        {:ok, image} = Image.from_binary(conn.resp_body)
        assert {Image.width(image), Image.height(image)} == unquote(Macro.escape(size))
      end
    end

    test "refuses a side longer than the output format takes with a 413" do
      path = "/demo/image/upload/w_100,h_65501,c_scale/landscape.jpg"
      conn = call(path, Provider.Cloudinary, max_pixels: 25_000_000)

      assert conn.status == 413
      assert error_tag(conn) == "output_too_large"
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

  # Each of these answered 500, or raised out of the plug.
  describe "a number far too large" do
    @paths [
      {Provider.Cloudflare, "/cdn-cgi/image/N/landscape.jpg",
       ["width=N", "blur=N", "sharpen=N", "brightness=N", "contrast=N", "saturation=N"] ++
         ["width=9,height=9,fit=cover,gravity=0.5xN", "trim=N%3B1%3B1%3B1"]},
      {Provider.Imgix, "/landscape.jpg?N",
       ["w=N", "w=N.5", "blur=N", "fp-x=N", "border=N,red", "border=N.5,red"] ++
         ["mark=https://e.com/o.png&mark-scale=N"]},
      {Provider.ImageKit, "/tr:N/landscape.jpg",
       ["w-N", "w-50,ar-N-1", "w-9,h-9,cm-extract,xc-N,yc-N", "e-shadow-x-N", "e-usm-N-N-N-N"]},
      {Provider.Cloudinary, "/demo/image/upload/N/landscape.jpg",
       ["w_N", "h_N", "a_N", "e_pixelate:N", "e_replace_color:red:N"] ++
         ["w_9,h_9,c_crop,g_xy_center,x_N,y_N"]},
      {Provider.IIIF, "/iiif/3/landscape.jpg/full/N/0/default.jpg",
       ["N,", ",N", "!N,N", "%5E!N,N", "pct:N"]}
    ]

    for {provider, path, forms} <- @paths, form <- forms do
      test "#{inspect(provider)} #{form}" do
        for number <- [String.duplicate("9", 400), "99999999999999999999"] do
          option = String.replace(unquote(form), "N", number)
          path = String.replace(unquote(path), "N", option, global: false)
          conn = call(path, unquote(provider))

          assert conn.status in [200, 400, 413]
        end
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
