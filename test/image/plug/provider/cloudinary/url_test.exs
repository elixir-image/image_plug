defmodule Image.Plug.Provider.Cloudinary.URLTest do
  use ExUnit.Case, async: true
  doctest Image.Plug.Provider.Cloudinary.URL

  alias Image.Plug.{Error, Source}
  alias Image.Plug.Provider.Cloudinary.URL

  defp build_conn(path, query \\ "") do
    %Plug.Conn{
      path_info: String.split(path, "/", trim: true),
      request_path: path,
      query_string: query
    }
  end

  describe "upload delivery" do
    test "single transform stage + simple source" do
      conn = build_conn("/demo/image/upload/w_200,c_fill/sample.jpg")

      assert {:ok, parsed} = URL.parse(conn, [])
      assert parsed.options == "w_200,c_fill"
      assert parsed.account == "demo"
      assert parsed.delivery == "upload"
      assert parsed.source == %Source{kind: :path, ref: "/sample.jpg"}
      assert parsed.signature == nil
    end

    test "no transform stage" do
      conn = build_conn("/demo/image/upload/sample.jpg")

      assert {:ok, parsed} = URL.parse(conn, [])
      assert parsed.options == ""
      assert parsed.source.ref == "/sample.jpg"
    end

    test "multi-stage transforms keep their stages, separated by /" do
      conn = build_conn("/demo/image/upload/w_200,c_fill/e_blur:300/sample.jpg")

      assert {:ok, parsed} = URL.parse(conn, [])
      assert parsed.options == "w_200,c_fill/e_blur:300"
    end

    test "nested folder source" do
      conn = build_conn("/demo/image/upload/w_200/photos/2026/sample.jpg")

      assert {:ok, parsed} = URL.parse(conn, [])
      assert parsed.options == "w_200"
      assert parsed.source.ref == "/photos/2026/sample.jpg"
    end

    # Each split is what the live CDN does with the same path.
    test "a segment is a transformation when each part is letters, an underscore and a value" do
      for {path, options, ref} <- [
            {"dpr_2.0,w_100/cat.jpg", "dpr_2.0,w_100", "/cat.jpg"},
            {"w_0.5/h_0.5/cat.jpg", "w_0.5/h_0.5", "/cat.jpg"},
            {"dpr_2.0,w_100/v1234/a/cat.jpg", "dpr_2.0,w_100", "/a/cat.jpg"},
            {"w_100,/cat.jpg", "w_100,", "/cat.jpg"},
            {"my_photos/cat.jpg", "my_photos", "/cat.jpg"},
            {"v1/my_photos/cat.jpg", "", "/my_photos/cat.jpg"},
            {"2024_trip/cat.jpg", "", "/2024_trip/cat.jpg"},
            {"W_100/cat.jpg", "", "/W_100/cat.jpg"},
            {"w_/cat.jpg", "", "/w_/cat.jpg"},
            {"_w/cat.jpg", "", "/_w/cat.jpg"},
            {"w_100,foo/cat.jpg", "", "/w_100,foo/cat.jpg"},
            {"ab1_5/cat.jpg", "", "/ab1_5/cat.jpg"},
            {"w_100/My_Photos/w_50/cat.jpg", "w_100", "/My_Photos/w_50/cat.jpg"},
            {"w_100/w_50", "w_100", "/w_50"},
            {"w_100.jpg", "", "/w_100.jpg"}
          ] do
        conn = Plug.Test.conn(:get, "/demo/image/upload/" <> path)
        assert {:ok, parsed} = URL.parse(conn, [])
        assert {path, parsed.options, parsed.source.ref} == {path, options, ref}
      end
    end

    test "a version before the source is dropped, and a folder named like one is not" do
      for {path, ref} <- [
            {"/demo/image/upload/v1234/a/cat.jpg", "/a/cat.jpg"},
            {"/demo/image/upload/w_20/v1/cat.jpg", "/cat.jpg"},
            {"/demo/image/upload/v1/v2/cat.jpg", "/v2/cat.jpg"},
            {"/demo/image/upload/a/v2/cat.jpg", "/a/v2/cat.jpg"},
            {"/demo/image/upload/v12", "/v12"},
            {"/demo/image/upload/v1x/cat.jpg", "/v1x/cat.jpg"}
          ] do
        assert {:ok, parsed} = URL.parse(Plug.Test.conn(:get, path), [])
        assert {path, parsed.source.ref} == {path, ref}
      end
    end

    test "a percent sign in a source or transformation is decoded once" do
      conn = Plug.Test.conn(:get, "/demo/image/upload/l_text:Arial_20:5%2525/100%2541.jpg")
      assert {:ok, parsed} = URL.parse(conn, [])
      assert parsed.options == "l_text:Arial_20:5%25"
      assert parsed.source.ref == "/100%41.jpg"
    end

    test "signed URL strips s--<sig>-- segment into :signature field" do
      conn = build_conn("/demo/image/upload/s--abc123def--/w_200/sample.jpg")

      assert {:ok, parsed} = URL.parse(conn, [])
      assert parsed.signature == "s--abc123def--"
      assert parsed.options == "w_200"
      assert parsed.source.ref == "/sample.jpg"
    end
  end

  describe "fetch delivery (web-proxy)" do
    test "absolute https source" do
      conn = build_conn("/demo/image/fetch/w_200/https:/assets.example.com/sunset.jpg")

      assert {:ok, parsed} = URL.parse(conn, [])
      assert parsed.delivery == "fetch"
      assert parsed.source == %Source{kind: :url, ref: "https://assets.example.com/sunset.jpg"}
    end
  end

  describe "mount + account" do
    test "honours :mount prefix" do
      conn = build_conn("/img/demo/image/upload/sample.jpg")

      assert {:ok, parsed} = URL.parse(conn, mount: "/img")
      assert parsed.account == "demo"
      assert parsed.source.ref == "/sample.jpg"
    end

    test "passes through paths not under :mount" do
      conn = build_conn("/other/demo/image/upload/sample.jpg")

      assert :unrecognised = URL.parse(conn, mount: "/img")
    end

    test "rejects mismatched account when :account is configured" do
      conn = build_conn("/other/image/upload/sample.jpg")

      assert {:error, %Error{tag: :malformed_url}} =
               URL.parse(conn, account: "demo")
    end
  end

  describe "malformed input" do
    test "missing source segment" do
      conn = build_conn("/demo/image/upload")

      assert {:error, %Error{tag: :malformed_url}} = URL.parse(conn, [])
    end

    test "fewer than 4 segments" do
      conn = build_conn("/demo/image")

      assert {:error, %Error{tag: :malformed_url}} = URL.parse(conn, [])
    end
  end
end
