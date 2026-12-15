defmodule Image.PlugTest do
  use ExUnit.Case, async: true
  import Plug.Test

  alias Image.Plug.{Error, Options}

  @fixtures Path.expand("../../fixtures/images", __DIR__)

  @keeps_source [
    {Image.Plug.Provider.Imgix, "/:file"},
    {Image.Plug.Provider.Imgix, "/:file?vsn=d"},
    {Image.Plug.Provider.Imgix, "/:file?w=8"},
    {Image.Plug.Provider.Cloudinary, "/demo/image/upload/:file"},
    {Image.Plug.Provider.Cloudinary, "/demo/image/upload/w_8/:file"}
  ]

  @negotiates [
    {Image.Plug.Provider.Cloudflare, "/acct/:file"},
    {Image.Plug.Provider.Cloudflare, "/acct/:file/public"},
    {Image.Plug.Provider.Cloudflare, "/acct/:file/width=8"},
    {Image.Plug.Provider.ImageKit, "/:file"},
    {Image.Plug.Provider.ImageKit, "/tr:w-8/:file"},
    {Image.Plug.Provider.Cloudflare, "/cdn-cgi/image/format=auto/:file"},
    {Image.Plug.Provider.Imgix, "/:file?auto=format"},
    {Image.Plug.Provider.Cloudinary, "/demo/image/upload/f_auto/:file"}
  ]

  defmodule StubProvider do
    @behaviour Image.Plug.Provider

    @impl true
    def parse(_conn, _options) do
      {:error, Error.new(:not_implemented, "stub")}
    end
  end

  defmodule StubResolver do
    @behaviour Image.Plug.SourceResolver

    @impl true
    def load(_source, _options) do
      {:error, Error.new(:not_implemented, "stub")}
    end
  end

  defp build_options(extra \\ []) do
    [
      provider: {Image.Plug.Provider.Cloudflare, []},
      source_resolver: {Image.Plug.SourceResolver.File, root: @fixtures},
      # Tests assert specific status codes, so opt out of the default
      # `:auto` policy which renders an error image (in dev/test).
      on_error: :status_text
    ]
    |> Keyword.merge(extra)
    |> Image.Plug.init()
  end

  describe "init/1" do
    test "validates and returns an Options struct" do
      options =
        Image.Plug.init(provider: {StubProvider, []}, source_resolver: {StubResolver, []})

      assert %Options{provider: StubProvider, source_resolver: StubResolver, on_error: :auto} =
               options
    end

    test "accepts a bare module as shorthand for {module, []}" do
      options = Image.Plug.init(provider: StubProvider, source_resolver: StubResolver)

      assert options.provider_options == []
      assert options.source_resolver_options == []
    end

    test "raises when :provider is missing" do
      assert_raise ArgumentError, ~r/required option :provider/, fn ->
        Image.Plug.init(source_resolver: {StubResolver, []})
      end
    end

    test "raises when :source_resolver is missing" do
      assert_raise ArgumentError, ~r/required option :source_resolver/, fn ->
        Image.Plug.init(provider: {StubProvider, []})
      end
    end

    test "refuses :persistence among the :variant_store options, where it would be ignored" do
      assert_raise ArgumentError, ~r/:variant_persistence/, fn ->
        Image.Plug.init(
          provider: {StubProvider, []},
          source_resolver: {StubResolver, []},
          variant_store:
            {Image.Plug.VariantStore.ETS,
             persistence: {Image.Plug.VariantStore.Persistence.File, path: "/tmp/v.json"}}
        )
      end
    end

    test "rejects an invalid :on_error value" do
      assert_raise ArgumentError, ~r/:on_error/, fn ->
        Image.Plug.init(
          provider: {StubProvider, []},
          source_resolver: {StubResolver, []},
          on_error: :wat
        )
      end
    end

    test "accepts {:status, code} for :on_error" do
      options =
        Image.Plug.init(
          provider: {StubProvider, []},
          source_resolver: {StubResolver, []},
          on_error: {:status, 500}
        )

      assert options.on_error == {:status, 500}
    end
  end

  describe "runtime configuration (:otp_app)" do
    test "init/1 with :otp_app defers resolution to a runtime tuple" do
      assert {:runtime, :image_plug, Image.Plug, []} = Image.Plug.init(otp_app: :image_plug)
    end

    test "init/1 raises ArgumentError for an :otp_app that is not an atom" do
      assert_raise ArgumentError, ~r/:otp_app option must be an atom/, fn ->
        Image.Plug.init(otp_app: "my_app")
      end
    end

    test "init/1 carries inline options as defaults and honours :key" do
      assert {:runtime, :image_plug, MyConfigKey, [on_error: :status_text]} =
               Image.Plug.init(otp_app: :image_plug, key: MyConfigKey, on_error: :status_text)
    end

    test "call/2 reads the configuration from the application env on each request" do
      key = RuntimeConfigRoundTrip

      Application.put_env(:image_plug, key,
        provider: {Image.Plug.Provider.Cloudflare, []},
        source_resolver: {Image.Plug.SourceResolver.File, root: @fixtures},
        on_error: :status_text
      )

      on_exit(fn ->
        Application.delete_env(:image_plug, key)
      end)

      runtime = Image.Plug.init(otp_app: :image_plug, key: key)

      conn =
        conn(:get, "/cdn-cgi/image/width=100,format=jpeg/sample.jpg")
        |> Image.Plug.call(runtime)

      assert conn.status == 200
      assert binary_part(conn.resp_body, 0, 3) == <<0xFF, 0xD8, 0xFF>>
    end

    test "application-env config overrides inline defaults per key" do
      key = RuntimeConfigOverride

      defaults = [
        provider: {Image.Plug.Provider.Cloudflare, []},
        source_resolver: {Image.Plug.SourceResolver.File, root: "/nonexistent"},
        on_error: :status_text
      ]

      # The runtime config supplies only a (valid) source resolver, which must
      # override the inline default pointing at a nonexistent root.
      Application.put_env(:image_plug, key,
        source_resolver: {Image.Plug.SourceResolver.File, root: @fixtures}
      )

      on_exit(fn ->
        Application.delete_env(:image_plug, key)
      end)

      runtime = Image.Plug.init([otp_app: :image_plug, key: key] ++ defaults)

      conn =
        conn(:get, "/cdn-cgi/image/width=100,format=jpeg/sample.jpg")
        |> Image.Plug.call(runtime)

      assert conn.status == 200
    end

    test "a change to the application env applies from the next request" do
      key = RuntimeConfigChange

      Application.put_env(:image_plug, key,
        provider: {Image.Plug.Provider.Cloudflare, []},
        source_resolver: {Image.Plug.SourceResolver.File, root: @fixtures},
        on_error: :status_text
      )

      on_exit(fn -> Application.delete_env(:image_plug, key) end)

      runtime = Image.Plug.init(otp_app: :image_plug, key: key)
      path = "/cdn-cgi/image/width=100,format=jpeg/sample.jpg"

      assert Image.Plug.call(conn(:get, path), runtime).status == 200

      Application.put_env(:image_plug, key,
        provider: {Image.Plug.Provider.Cloudflare, []},
        source_resolver: {Image.Plug.SourceResolver.File, root: "/nonexistent"},
        on_error: :status_text
      )

      assert Image.Plug.call(conn(:get, path), runtime).status == 404
      # Nothing is memoised: no `:persistent_term` entry names this mount.
      refute Enum.any?(:persistent_term.get(), fn {stored_key, _value} ->
               match?({Image.Plug, :runtime_options, _, _, _}, stored_key)
             end)
    end

    test "an invalid runtime configuration raises on the first request" do
      key = RuntimeConfigInvalid

      # :provider is missing, so Options.new! raises when resolved.
      Application.put_env(:image_plug, key,
        source_resolver: {Image.Plug.SourceResolver.File, root: @fixtures}
      )

      on_exit(fn ->
        Application.delete_env(:image_plug, key)
      end)

      runtime = Image.Plug.init(otp_app: :image_plug, key: key)

      assert_raise ArgumentError, ~r/required option :provider/, fn ->
        Image.Plug.call(conn(:get, "/cdn-cgi/image/width=100/sample.jpg"), runtime)
      end
    end
  end

  describe "end-to-end round trip" do
    test "transforms a JPEG fixture and streams it back as a chunked WebP" do
      options = build_options()

      conn =
        conn(:get, "/cdn-cgi/image/width=200,fit=cover,format=webp/sample.jpg")
        |> Plug.Conn.put_req_header("accept", "image/webp,*/*")
        |> Image.Plug.call(options)

      assert conn.status == 200
      assert Plug.Conn.get_resp_header(conn, "content-type") == ["image/webp"]
      assert conn.state == :chunked

      # The chunked body is collected by Plug.Test into resp_body for
      # introspection.
      body = conn.resp_body
      assert byte_size(body) > 0
      assert binary_part(body, 0, 4) == "RIFF"
    end

    test "streams a JPEG output by default for format=jpeg" do
      options = build_options()

      conn =
        conn(:get, "/cdn-cgi/image/width=100,format=jpeg/sample.jpg")
        |> Image.Plug.call(options)

      assert conn.status == 200
      assert Plug.Conn.get_resp_header(conn, "content-type") == ["image/jpeg"]
      assert binary_part(conn.resp_body, 0, 3) == <<0xFF, 0xD8, 0xFF>>
    end

    test "output-only options reach the encoder" do
      options = build_options()

      for {path, content_type} <- [
            {"/cdn-cgi/image/format=jpeg/sample.jpg", "image/jpeg"},
            {"/cdn-cgi/image/format=png/sample.jpg", "image/png"},
            {"/cdn-cgi/image/format=auto/alpha.png", "image/png"},
            {"/cdn-cgi/image/onerror=redirect/alpha.png", "image/png"}
          ] do
        conn =
          :get
          |> conn(path)
          |> Plug.Conn.put_req_header("accept", "image/png,*/*")
          |> Image.Plug.call(options)

        assert conn.status == 200, path
        assert Plug.Conn.get_resp_header(conn, "content-type") == [content_type], path
      end
    end

    test "binary and JSON responses carry no charset; text responses keep it" do
      options = build_options()

      json =
        conn(:get, "/cdn-cgi/image/format=json/sample.jpg")
        |> Image.Plug.call(options)

      assert json.status == 200
      assert Plug.Conn.get_resp_header(json, "content-type") == ["application/json"]

      error =
        conn(:get, "/cdn-cgi/image/width=100/missing.jpg")
        |> Image.Plug.call(options)

      assert Plug.Conn.get_resp_header(error, "content-type") == ["text/plain; charset=utf-8"]

      placeholder =
        conn(:get, "/cdn-cgi/image/width=100/missing.jpg")
        |> Image.Plug.call(build_options(on_error: :render_error_image))

      assert Plug.Conn.get_resp_header(placeholder, "content-type") == ["image/png"]
    end

    test "width=auto resolves to the source width and round-trips" do
      options = build_options()

      conn =
        conn(:get, "/cdn-cgi/image/width=auto,format=jpeg/sample.jpg")
        |> Image.Plug.call(options)

      assert conn.status == 200
      assert binary_part(conn.resp_body, 0, 3) == <<0xFF, 0xD8, 0xFF>>
    end

    test "missing source file responds with 404 :source_not_found" do
      options = build_options()

      conn =
        conn(:get, "/cdn-cgi/image/width=200/missing.jpg")
        |> Image.Plug.call(options)

      assert conn.status == 404
      assert Plug.Conn.get_resp_header(conn, "x-image-plug-error") == ["source_not_found"]
    end

    test "a non-image URL passes through untouched and un-halted" do
      options = build_options()

      conn =
        conn(:get, "/some/wrong/path.jpg")
        |> Image.Plug.call(options)

      # The plug does not recognise the URL as its own, so it leaves the
      # conn alone for the host application's remaining plugs.
      refute conn.halted
      assert conn.state == :unset
      assert conn.status == nil
    end

    test "a malformed cdn-cgi URL responds with 400 :malformed_url" do
      options = build_options()

      conn =
        conn(:get, "/cdn-cgi/image/width=100")
        |> Image.Plug.call(options)

      assert conn.status == 400
      assert conn.halted
      assert Plug.Conn.get_resp_header(conn, "x-image-plug-error") == ["malformed_url"]
    end

    test "unknown option responds with 400 :unknown_option" do
      options = build_options()

      conn =
        conn(:get, "/cdn-cgi/image/wat=1/sample.jpg")
        |> Image.Plug.call(options)

      assert conn.status == 400
      assert Plug.Conn.get_resp_header(conn, "x-image-plug-error") == ["unknown_option"]
    end

    test "hosted URL form with an unknown variant returns 404 :variant_not_found" do
      options =
        build_options(provider: {Image.Plug.Provider.Cloudflare, hosted_account_hash: "acct"})

      conn =
        conn(:get, "/acct/img/this-variant-does-not-exist")
        |> Image.Plug.call(options)

      assert conn.status == 404
      assert Plug.Conn.get_resp_header(conn, "x-image-plug-error") == ["variant_not_found"]
    end

    test "hosted URL form with an options tail round-trips" do
      options =
        build_options(provider: {Image.Plug.Provider.Cloudflare, hosted_account_hash: "acct"})

      conn =
        conn(:get, "/acct/sample.jpg/width=100,format=jpeg")
        |> Image.Plug.call(options)

      # The File resolver reads the hosted image id as a path under
      # its root.
      assert conn.status == 200
      assert Image.width(Image.from_binary!(conn.resp_body)) == 100
    end
  end

  describe "variant resolution (M4)" do
    setup do
      table = :"plugvariant_#{System.unique_integer([:positive])}"
      name = :"#{table}_server"

      start_supervised!({Image.Plug.VariantStore.ETS, name: name, table: table, seed: []})

      Image.Plug.put_variant(
        "thumbnail",
        "width=100,height=100,fit=cover,format=jpeg",
        table: table,
        server: name
      )

      plug_options =
        Image.Plug.init(
          provider: {Image.Plug.Provider.Cloudflare, hosted_account_hash: "acct"},
          source_resolver: {Image.Plug.SourceResolver.Composite, file: [root: @fixtures]},
          variant_store: {Image.Plug.VariantStore.ETS, [table: table, server: name]},
          on_error: :status_text
        )

      %{plug_options: plug_options}
    end

    test "hosted URL with a known variant returns the transformed image", %{
      plug_options: plug_options
    } do
      conn =
        conn(:get, "/acct/sample.jpg/thumbnail")
        |> Image.Plug.call(plug_options)

      assert conn.status == 200
      assert Plug.Conn.get_resp_header(conn, "content-type") == ["image/jpeg"]
      assert binary_part(conn.resp_body, 0, 3) == <<0xFF, 0xD8, 0xFF>>
    end

    test "the implicit `public` variant is always resolvable", %{plug_options: plug_options} do
      # `public` is seeded by the GenServer and is the empty pipeline.
      # It negotiates the format, which without an Accept header is the
      # source's.
      conn =
        conn(:get, "/acct/sample.jpg")
        |> Image.Plug.call(plug_options)

      assert conn.status == 200
    end

    test "unknown variant returns 404 :variant_not_found", %{plug_options: plug_options} do
      conn =
        conn(:get, "/acct/sample.jpg/this-does-not-exist")
        |> Image.Plug.call(plug_options)

      assert conn.status == 404
    end
  end

  describe "on_error policy (M6)" do
    test ":render_error_image returns a 200 PNG placeholder for malformed URLs" do
      options = build_options(on_error: :render_error_image)

      conn =
        conn(:get, "/cdn-cgi/image/width=100")
        |> Image.Plug.call(options)

      assert conn.status == 200
      assert Plug.Conn.get_resp_header(conn, "content-type") == ["image/png"]
      assert Plug.Conn.get_resp_header(conn, "x-image-plug-error") == ["malformed_url"]
      assert Plug.Conn.get_resp_header(conn, "cache-control") == ["no-store"]
      # PNG magic bytes.
      assert binary_part(conn.resp_body, 0, 4) == <<0x89, "PNG">>

      {:ok, placeholder} = Image.from_binary(conn.resp_body)
      assert {400, 300, _bands} = Image.shape(placeholder)
    end

    test ":fallback_to_source streams the source when interpreter fails after load" do
      # Construct a request that successfully loads the source but
      # fails during interpretation. The Segment operation is implemented
      # as a no-operation, so we need a different operation. Use Resize with
      # zero-size to force a libvips failure (target=0 is rejected).
      # In practice the parser blocks width=0; use a Pipeline with
      # a Draw operation that has no resolver.
      options =
        build_options(
          on_error: :fallback_to_source,
          # Override the source_resolver with a stub that returns an
          # image plus content_type, then uses the file resolver
          # under the hood.
          source_resolver: {Image.Plug.SourceResolver.File, root: @fixtures}
        )

      # Build a URL that loads sample.jpg then runs a Draw operation (no
      # resolver -> :invalid_option mid-pipeline).
      inner =
        URI.encode("url(https://example.com/wm.png)", &URI.char_unreserved?/1)

      conn =
        conn(:get, "/cdn-cgi/image/draw=#{inner},format=jpeg/sample.jpg")
        |> Image.Plug.call(options)

      # Source loaded successfully, then Draw failed because the
      # source resolver doesn't handle :url. Fallback streams the
      # original source as JPEG.
      assert conn.status == 200
      assert Plug.Conn.get_resp_header(conn, "content-type") == ["image/jpeg"]
      assert Plug.Conn.get_resp_header(conn, "x-image-plug-error") != []
      assert Plug.Conn.get_resp_header(conn, "cache-control") == ["no-store"]
      assert binary_part(conn.resp_body, 0, 3) == <<0xFF, 0xD8, 0xFF>>
    end

    @tag :tmp_dir
    test ":fallback_to_source keeps a GIF source a GIF, with its transparency", %{
      tmp_dir: tmp_dir
    } do
      image = Image.new!(16, 12, color: [200, 30, 30, 0])
      Image.write!(image, Path.join(tmp_dir, "a.gif"))
      resolver = {Image.Plug.SourceResolver.File, root: tmp_dir}
      options = build_options(on_error: :fallback_to_source, source_resolver: resolver)
      overlay = URI.encode("url(https://example.com/wm.png)", &URI.char_unreserved?/1)

      conn = Image.Plug.call(conn(:get, "/cdn-cgi/image/draw=#{overlay}/a.gif"), options)

      assert Plug.Conn.get_resp_header(conn, "x-image-plug-error") != []
      assert Plug.Conn.get_resp_header(conn, "content-type") == ["image/gif"]
      assert [_, _, _, 0] = Image.get_pixel!(Image.from_binary!(conn.resp_body), 1, 1)
    end

    test ":fallback_to_source falls through to status when source load fails" do
      options = build_options(on_error: :fallback_to_source)

      conn =
        conn(:get, "/cdn-cgi/image/width=200/missing.jpg")
        |> Image.Plug.call(options)

      # Source never loaded -> nothing to fall back to.
      assert conn.status == 404
    end

    test "{:status, code} responds with the given status for any error" do
      options = build_options(on_error: {:status, 500})

      conn =
        conn(:get, "/cdn-cgi/image/wat=1/sample.jpg")
        |> Image.Plug.call(options)

      assert conn.status == 500
    end
  end

  describe "a source that is cut short" do
    @describetag :tmp_dir

    # Serves the overlay a `draw=` URL names from the files as well.
    defmodule FilesResolver do
      @behaviour Image.Plug.SourceResolver

      @impl true
      def load(source, options) do
        Image.Plug.SourceResolver.File.load(path(source), options)
      end

      @impl true
      def etag_seed(source, options) do
        Image.Plug.SourceResolver.File.etag_seed(path(source), options)
      end

      defp path(%Image.Plug.Source{kind: :url, ref: url}) do
        %Image.Plug.Source{kind: :path, ref: URI.parse(url).path}
      end

      defp path(source) do
        source
      end
    end

    # Each format, whole and cut to 60% of its bytes.
    setup %{tmp_dir: tmp_dir} do
      File.cp!(Path.join(@fixtures, "landscape.jpg"), Path.join(tmp_dir, "whole.jpg"))
      image = Image.open!(Path.join(tmp_dir, "whole.jpg"))

      writers = [
        {"cut.jpg", ".jpg", []},
        {"progressive.jpg", ".jpg", [progressive: true]},
        {"cut.png", ".png", []},
        {"cut.gif", ".gif", []},
        {"cut.webp", ".webp", []}
      ]

      for {name, suffix, options} <- writers do
        bytes = Image.write!(image, :memory, [suffix: suffix] ++ options)
        part = binary_part(bytes, 0, div(byte_size(bytes) * 6, 10))
        File.write!(Path.join(tmp_dir, name), part)
      end

      %{files: Enum.map(writers, &elem(&1, 0))}
    end

    defp call_cut(path, tmp_dir, extra \\ []) do
      {resolver_options, extra} = Keyword.pop(extra, :resolver_options, [])
      resolver = {FilesResolver, [root: tmp_dir] ++ resolver_options}

      :get
      |> conn("/cdn-cgi/image/" <> path)
      |> Image.Plug.call(build_options([source_resolver: resolver] ++ extra))
    end

    test "is refused with a 415 that is not cached", %{files: files, tmp_dir: tmp_dir} do
      cache_dir = Path.join(tmp_dir, "cache")
      cache = [derivative_cache: {Image.Plug.DerivativeCache.File, dir: cache_dir}]

      for file <- files, options <- ["width=100,format=jpeg", "format=webp"] do
        conn = call_cut("#{options}/#{file}", tmp_dir, cache)

        assert {file, conn.status} == {file, 415}

        assert Plug.Conn.get_resp_header(conn, "x-image-plug-error") == [
                 "unsupported_source_format"
               ]

        assert Plug.Conn.get_resp_header(conn, "cache-control") == ["no-store"]
        assert Plug.Conn.get_resp_header(conn, "etag") == []
      end

      assert Path.wildcard(Path.join(cache_dir, "**/*")) == []
      assert call_cut("width=100,format=jpeg/whole.jpg", tmp_dir).status == 200
    end

    test "is not served by :fallback_to_source", %{files: files, tmp_dir: tmp_dir} do
      for file <- files do
        conn = call_cut("width=100/#{file}", tmp_dir, on_error: :fallback_to_source)
        assert {file, conn.status} == {file, 415}
      end
    end

    test "is refused as an overlay", %{files: files, tmp_dir: tmp_dir} do
      for file <- ["whole.jpg" | files] do
        status =
          if file == "whole.jpg" do
            200
          else
            415
          end

        overlay = URI.encode("url(https://example.com/#{file})", &URI.char_unreserved?/1)
        conn = call_cut("draw=#{overlay},format=jpeg/whole.jpg", tmp_dir)

        assert {file, conn.status} == {file, status}
      end
    end

    test "still describes itself, and is served with :fail_on set to :none", %{tmp_dir: tmp_dir} do
      assert call_cut("format=json/cut.jpg", tmp_dir).status == 200

      conn = call_cut("width=100/cut.jpg", tmp_dir, resolver_options: [fail_on: :none])
      assert conn.status == 200
    end
  end

  describe "ImageKit layers" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      for {name, size, color} <- [
            {"base", 100, [0, 0, 255]},
            {"a", 20, [255, 0, 0]},
            {"b", 20, [0, 255, 0]}
          ] do
        Image.write!(Image.new!(size, size, color: color), Path.join(tmp_dir, "#{name}.png"))
      end

      :ok
    end

    defp layered(url, tmp_dir) do
      options =
        build_options(
          provider: {Image.Plug.Provider.ImageKit, []},
          source_resolver: {Image.Plug.SourceResolver.File, root: tmp_dir}
        )

      :get
      |> conn(url)
      |> Image.Plug.call(options)
    end

    test "are loaded from the sources and drawn, from a path or base64", %{tmp_dir: tmp_dir} do
      encoded = URI.encode_www_form(Base.encode64("a.png"))

      for url <- [
            "/tr:f-png,l-image,i-a.png,t-false,lx-10,ly-10,l-end/base.png",
            "/base.png?tr=f-png,l-image,ie-#{encoded},t-false,lx-10,ly-10,l-end"
          ] do
        conn = layered(url, tmp_dir)
        assert {url, conn.status} == {url, 200}

        image = Image.from_binary!(conn.resp_body)
        assert Image.get_pixel!(image, 15, 15) == [255, 0, 0]
        assert Image.get_pixel!(image, 35, 35) == [0, 0, 255]
      end
    end

    test "are part of the ETag, the nested ones too", %{tmp_dir: tmp_dir} do
      url = "/tr:f-png,l-image,i-a.png,t-false,l-image,i-b.png,t-false,w-5,l-end,l-end/base.png"
      etag = fn -> Plug.Conn.get_resp_header(layered(url, tmp_dir), "etag") end

      before = etag.()
      assert [_etag] = before
      assert etag.() == before

      Image.write!(Image.new!(21, 21, color: [9, 9, 9]), Path.join(tmp_dir, "b.png"))
      refute etag.() == before
    end

    test "that cannot be drawn are an error", %{tmp_dir: tmp_dir} do
      for {layer, status} <- [
            {"l-image,i-missing.png,l-end", 404},
            {"l-image,i-a.png,l-image,i-missing.png,l-end,l-end", 404},
            {"l-image,i-..@@a.png,l-end", 400},
            {"l-image,i-a.png", 400},
            {"l-text,i-Hello,l-end", 400}
          ] do
        assert {layer, layered("/tr:#{layer}/base.png", tmp_dir).status} == {layer, status}
      end
    end
  end

  describe ":auto policy resolution" do
    # `Image.Plug.__auto_policy__/1` is the pure mapping that `:auto`
    # uses once the env has been detected. Testing it directly covers
    # the release path (Mix stripped -> env == nil), which cannot be
    # exercised end-to-end from a suite that itself runs under Mix.

    test ":prod maps to :fallback_to_source (production-safe)" do
      assert Image.Plug.__auto_policy__(:prod) == :fallback_to_source
    end

    test "nil (release, Mix unavailable) maps to :fallback_to_source" do
      # Regression: a mix release strips Mix, so `Mix.env/0` is
      # unavailable and env detection returns `nil`. Before the fix
      # this fell through to `:render_error_image`, showing a visible
      # error card in production (GitHub issue #3).
      assert Image.Plug.__auto_policy__(nil) == :fallback_to_source
    end

    test ":dev, :test, and other envs map to :render_error_image" do
      assert Image.Plug.__auto_policy__(:dev) == :render_error_image
      assert Image.Plug.__auto_policy__(:test) == :render_error_image
      assert Image.Plug.__auto_policy__(:staging) == :render_error_image
    end
  end

  describe "cache headers (M6)" do
    test "successful response carries ETag and Cache-Control" do
      options = build_options()

      conn =
        conn(:get, "/cdn-cgi/image/width=100,format=jpeg/sample.jpg")
        |> Image.Plug.call(options)

      assert conn.status == 200
      assert [etag] = Plug.Conn.get_resp_header(conn, "etag")
      assert etag =~ ~r/\A"[A-Za-z0-9_-]+"\z/
      assert [_] = Plug.Conn.get_resp_header(conn, "cache-control")
    end

    test "Vary names Accept only when Accept chooses the format, beside the host's own Vary" do
      options = build_options()

      for {format, vary} <- [
            {"format=auto", ["Accept", "Origin"]},
            # Cloudflare encodes a WebP only for a request that accepts it.
            {"format=webp", ["Accept", "Origin"]},
            {"format=jpeg", ["Origin"]},
            {"height=50", ["Origin"]}
          ] do
        conn =
          conn(:get, "/cdn-cgi/image/width=100,#{format}/sample.jpg")
          |> Plug.Conn.put_resp_header("vary", "Origin")
          |> Image.Plug.call(options)

        assert conn.status == 200
        assert {format, Enum.sort(Plug.Conn.get_resp_header(conn, "vary"))} == {format, vary}

        [etag] = Plug.Conn.get_resp_header(conn, "etag")

        again =
          conn(:get, "/cdn-cgi/image/width=100,#{format}/sample.jpg")
          |> Plug.Conn.put_req_header("if-none-match", etag)
          |> Plug.Conn.put_resp_header("vary", "Origin")
          |> Image.Plug.call(options)

        assert again.status == 304
        assert {format, Enum.sort(Plug.Conn.get_resp_header(again, "vary"))} == {format, vary}
      end
    end

    test "If-None-Match matching ETag returns 304" do
      options = build_options()

      first =
        conn(:get, "/cdn-cgi/image/width=100,format=jpeg/sample.jpg")
        |> Image.Plug.call(options)

      [etag] = Plug.Conn.get_resp_header(first, "etag")

      second =
        conn(:get, "/cdn-cgi/image/width=100,format=jpeg/sample.jpg")
        |> Plug.Conn.put_req_header("if-none-match", etag)
        |> Image.Plug.call(options)

      assert second.status == 304
      assert second.resp_body == ""
    end

    test "If-None-Match takes a list, a weak ETag and an asterisk" do
      options = build_options()
      url = "/cdn-cgi/image/width=100,format=jpeg/sample.jpg"

      [etag] =
        conn(:get, url)
        |> Image.Plug.call(options)
        |> Plug.Conn.get_resp_header("etag")

      for {value, status} <- [
            {"W/" <> etag, 304},
            {~s("other", ) <> etag, 304},
            {"*", 304},
            {~s("other"), 200},
            {~s("*"), 200}
          ] do
        conn =
          conn(:get, url)
          |> Plug.Conn.put_req_header("if-none-match", value)
          |> Image.Plug.call(options)

        assert {value, conn.status} == {value, status}
        assert Plug.Conn.get_resp_header(conn, "etag") == [etag]
      end
    end

    test "format=auto reads every Accept header and does not send a type it refuses" do
      options = build_options()

      for {headers, expected} <- [
            {["image/avif;q=0, image/webp"], "image/webp"},
            {["image/avif;q=0, image/webp;q=0"], "image/jpeg"},
            {["text/html", "image/webp"], "image/webp"}
          ] do
        conn = conn(:get, "/cdn-cgi/image/width=100,format=auto/sample.jpg")
        accept = Enum.map(headers, &{"accept", &1})
        conn = Image.Plug.call(%{conn | req_headers: accept}, options)

        assert {headers, Plug.Conn.get_resp_header(conn, "content-type")} == {headers, [expected]}
      end
    end

    test "ETag is stable across option ordering" do
      options = build_options()

      conn_a =
        conn(:get, "/cdn-cgi/image/width=100,format=jpeg/sample.jpg")
        |> Image.Plug.call(options)

      conn_b =
        conn(:get, "/cdn-cgi/image/format=jpeg,width=100/sample.jpg")
        |> Image.Plug.call(options)

      [etag_a] = Plug.Conn.get_resp_header(conn_a, "etag")
      [etag_b] = Plug.Conn.get_resp_header(conn_b, "etag")
      assert etag_a == etag_b
    end

    # The ETag (and the derivative-cache key) must name the format the
    # body is in, or a cache serves one client's format to another.
    test "format=auto: requests share an ETag exactly when their bodies share a format" do
      options = build_options()

      responses =
        for accept <- [
              "image/avif,image/webp,*/*",
              "image/webp,image/png,image/svg+xml,image/*;q=0.8,*/*;q=0.5",
              "image/webp",
              "*/*",
              "image/*",
              "image/jpeg"
            ] do
          conn =
            conn(:get, "/cdn-cgi/image/width=100,format=auto/sample.jpg")
            |> Plug.Conn.put_req_header("accept", accept)
            |> Image.Plug.call(options)

          [etag] = Plug.Conn.get_resp_header(conn, "etag")
          [content_type] = Plug.Conn.get_resp_header(conn, "content-type")
          {accept, content_type, etag}
        end

      for {_, type_a, etag_a} <- responses, {_, type_b, etag_b} <- responses do
        assert type_a == type_b == (etag_a == etag_b)
      end

      types = Map.new(responses, fn {accept, type, _etag} -> {accept, type} end)
      assert types["image/webp,image/png,image/svg+xml,image/*;q=0.8,*/*;q=0.5"] == "image/webp"
      assert types["*/*"] == "image/jpeg"
      assert types["image/*"] == "image/jpeg"
    end
  end

  # Measured on the live CDNs on 2026-12-12 with both `Accept` headers.
  describe "the output format when the URL names none" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      image = Image.new!(16, 12, color: [200, 30, 30, 0])

      for file <- ["a.png", "a.webp", "a.gif"] do
        Image.write!(image, Path.join(tmp_dir, file))
      end

      flat = Image.flatten!(image)
      Image.write!(flat, Path.join(tmp_dir, "a.jpg"))
      Image.write!(flat, Path.join(tmp_dir, "opaque.png"))

      :ok
    end

    defp content_type(provider, path, accept, tmp_dir) do
      options =
        build_options(
          provider: {provider, provider_options(provider)},
          source_resolver: {Image.Plug.SourceResolver.File, root: tmp_dir}
        )

      conn =
        :get
        |> conn(path)
        |> Plug.Conn.put_req_header("accept", accept)
        |> Image.Plug.call(options)

      assert conn.status == 200
      [content_type] = Plug.Conn.get_resp_header(conn, "content-type")

      if content_type != "image/jpeg" and not String.contains?(path, ["a.jpg", "opaque"]) do
        decoded = Image.from_binary!(conn.resp_body)
        assert [_, _, _, 0] = Image.get_pixel!(decoded, 1, 1)
      end

      content_type
    end

    defp provider_options(Image.Plug.Provider.Cloudflare) do
      [hosted_account_hash: "acct"]
    end

    defp provider_options(_provider) do
      []
    end

    test "is the source's format, with its transparency", %{tmp_dir: tmp_dir} do
      for {provider, path} <- @keeps_source,
          {file, expected} <- [
            {"a.jpg", "image/jpeg"},
            {"a.png", "image/png"},
            {"a.webp", "image/webp"},
            {"a.gif", "image/gif"}
          ],
          accept <- ["image/avif,image/webp,*/*", "*/*"] do
        path = String.replace(path, ":file", file)
        assert {path, content_type(provider, path, accept, tmp_dir)} == {path, expected}
      end
    end

    test "is negotiated where the CDN negotiates it, or when the URL asks", %{tmp_dir: tmp_dir} do
      for {provider, path} <- @negotiates,
          {file, source_type} <- [{"a.jpg", "image/jpeg"}, {"a.png", "image/png"}],
          {accept, expected} <- [{"image/webp,*/*", "image/webp"}, {"*/*", source_type}] do
        path = String.replace(path, ":file", file)
        assert {path, content_type(provider, path, accept, tmp_dir)} == {path, expected}
      end
    end

    # Measured on the live CDNs, 2026-12-15: Cloudinary's `f_auto` alone
    # chooses JPEG XL, ahead of AVIF and WebP, and `f_jxl` and `fm=jxl` write
    # it whatever the request accepts.
    @tag :jxl
    test "is JPEG XL for Cloudinary's f_auto, and where the URL names it", %{tmp_dir: tmp_dir} do
      cloudinary = Image.Plug.Provider.Cloudinary

      for {provider, path} <- @negotiates,
          file <- ["a.jpg", "a.png"] do
        path = String.replace(path, ":file", file)

        expected =
          if provider == cloudinary do
            "image/jxl"
          else
            "image/webp"
          end

        assert {path, content_type(provider, path, "image/jxl,image/webp,*/*", tmp_dir)} ==
                 {path, expected}
      end

      for {provider, path} <- [
            {cloudinary, "/demo/image/upload/f_jxl/a.png"},
            {Image.Plug.Provider.Imgix, "/a.png?fm=jxl"}
          ] do
        assert {path, content_type(provider, path, "*/*", tmp_dir)} == {path, "image/jxl"}
      end
    end

    @tag :no_jxl
    test "is never JPEG XL where libvips cannot write it", %{tmp_dir: tmp_dir} do
      for {provider, path} <- [
            {Image.Plug.Provider.Cloudinary, "/demo/image/upload/f_auto/a.png"},
            {Image.Plug.Provider.Cloudinary, "/demo/image/upload/f_jxl/a.png"},
            {Image.Plug.Provider.Imgix, "/a.png?fm=jxl"}
          ] do
        assert {path, content_type(provider, path, "image/jxl,image/webp,*/*", tmp_dir)} ==
                 {path, "image/webp"}
      end
    end

    # Measured on developers.cloudflare.com, 2026-12-13.
    test "of a Cloudflare URL is PNG with an alpha band and JPEG without", %{tmp_dir: tmp_dir} do
      cloudflare = Image.Plug.Provider.Cloudflare

      for path <- ["/cdn-cgi/image/width=8/:file", "/cdn-cgi/image/quality=50/:file"],
          {file, expected} <- [
            {"a.jpg", "image/jpeg"},
            {"opaque.png", "image/jpeg"},
            {"a.png", "image/png"},
            {"a.webp", "image/png"},
            {"a.gif", "image/png"}
          ],
          accept <- ["image/avif,image/webp,*/*", "*/*"] do
        path = String.replace(path, ":file", file)
        assert {path, content_type(cloudflare, path, accept, tmp_dir)} == {path, expected}
      end
    end

    test "of a Cloudflare AVIF or WebP the request does not accept is PNG or JPEG",
         %{tmp_dir: tmp_dir} do
      cloudflare = Image.Plug.Provider.Cloudflare

      for {path, accept, expected} <- [
            {"/cdn-cgi/image/format=webp/a.png", "*/*", "image/png"},
            {"/cdn-cgi/image/format=webp/a.jpg", "*/*", "image/jpeg"},
            {"/cdn-cgi/image/format=webp/a.jpg", "image/webp,*/*", "image/webp"},
            {"/cdn-cgi/image/format=avif/a.jpg", "image/webp,*/*", "image/jpeg"},
            {"/cdn-cgi/image/format=auto/opaque.png", "*/*", "image/jpeg"},
            {"/cdn-cgi/image/format=auto/a.webp", "*/*", "image/png"},
            {"/cdn-cgi/image/format=png/opaque.png", "*/*", "image/png"},
            {"/cdn-cgi/image/format=jpeg/a.png", "image/webp,*/*", "image/jpeg"}
          ] do
        assert {path, accept, content_type(cloudflare, path, accept, tmp_dir)} ==
                 {path, accept, expected}
      end
    end

    defmodule PassthroughProvider do
      @behaviour Image.Plug.Provider

      @impl true
      def parse(conn, _options) do
        with {:ok, source} <- Image.Plug.Source.path(conn.request_path) do
          {:ok, {:passthrough, source}}
        end
      end
    end

    test "of a provider's passthrough is the source's, without its metadata", %{tmp_dir: tmp_dir} do
      assert content_type(PassthroughProvider, "/a.png", "image/webp", tmp_dir) == "image/png"

      options = build_options(provider: {PassthroughProvider, []})
      conn = Image.Plug.call(conn(:get, "/gps.jpg"), options)

      {:ok, source_fields} =
        Vix.Vips.Image.header_field_names(Image.open!(@fixtures <> "/gps.jpg"))

      {:ok, fields} = Vix.Vips.Image.header_field_names(Image.from_binary!(conn.resp_body))
      assert Enum.any?(source_fields, &String.contains?(&1, "GPS"))
      refute Enum.any?(fields, &String.contains?(&1, "GPS"))
    end
  end

  describe "Draw / overlay (M5)" do
    defmodule WatermarkResolver do
      @behaviour Image.Plug.SourceResolver

      @impl true
      def load(%Image.Plug.Source{kind: :url}, options) do
        # Stub: the test passes a fixture path via the resolver
        # options instead of doing a real HTTP fetch.
        path = Keyword.fetch!(options, :fixture)
        {:ok, image} = Image.open(path)

        meta = %{content_type: "image/png", etag_seed: path}
        {:ok, image, meta}
      end

      def load(%Image.Plug.Source{kind: :path} = source, options) do
        Image.Plug.SourceResolver.File.load(source, options)
      end
    end

    test "URL with draw=url(...) composes the overlay" do
      watermark_path = Path.expand("../../fixtures/images/watermark.png", __DIR__)

      plug_options =
        Image.Plug.init(
          provider: {Image.Plug.Provider.Cloudflare, []},
          source_resolver:
            {Image.Plug.SourceResolver.Composite,
             file: [root: @fixtures], http: [fixture: watermark_path]}
        )

      # Replace the http resolver with our local stub for this test.
      plug_options = %{
        plug_options
        | source_resolver: WatermarkResolver,
          source_resolver_options: [root: @fixtures, fixture: watermark_path]
      }

      # Inner URLs and `;` need percent-encoding because the path
      # otherwise gets split by `Plug.Conn` on `/` and `;`.
      inner =
        URI.encode(
          "url(https://example.com/wm.png);right=10;bottom=10",
          &URI.char_unreserved?/1
        )

      url = "/cdn-cgi/image/width=400,format=jpeg,draw=#{inner}/sample.jpg"

      conn =
        conn(:get, url)
        |> Image.Plug.call(plug_options)

      assert conn.status == 200
      assert binary_part(conn.resp_body, 0, 3) == <<0xFF, 0xD8, 0xFF>>
    end
  end

  describe "mounting in a Phoenix endpoint pipeline" do
    # Simulates `plug Image.Plug` followed by another plug in an
    # endpoint: the downstream plug only runs (and sends) when
    # Image.Plug passed the request through un-halted. Before the
    # passthrough/halt fix, a non-image request errored and a served
    # image left the conn un-halted, so the downstream send raised
    # `Plug.Conn.AlreadySentError`.
    defp run_pipeline(conn, options) do
      conn = Image.Plug.call(conn, options)

      if conn.halted do
        conn
      else
        Plug.Conn.send_resp(conn, 204, "downstream")
      end
    end

    test "a non-image request flows to the downstream plug" do
      conn = run_pipeline(conn(:get, "/"), build_options())

      assert conn.status == 204
      assert conn.resp_body == "downstream"
    end

    test "an unrelated nested path flows to the downstream plug" do
      conn = run_pipeline(conn(:get, "/users/42/edit"), build_options())

      assert conn.status == 204
    end

    test "a served image halts before the downstream plug" do
      conn =
        run_pipeline(
          conn(:get, "/cdn-cgi/image/width=50,format=jpeg/sample.jpg"),
          build_options()
        )

      assert conn.halted
      assert conn.status == 200
      refute conn.resp_body == "downstream"
    end

    test "a malformed image request errors and halts, no downstream send" do
      conn = run_pipeline(conn(:get, "/cdn-cgi/image/width=50"), build_options())

      assert conn.halted
      assert conn.status == 400
      assert Plug.Conn.get_resp_header(conn, "x-image-plug-error") == ["malformed_url"]
    end

    test "with a mount prefix, only requests under it are claimed" do
      options = build_options(provider: {Image.Plug.Provider.Cloudflare, mount: "/img"})

      passthrough = run_pipeline(conn(:get, "/dashboard"), options)
      assert passthrough.status == 204

      served =
        run_pipeline(conn(:get, "/img/cdn-cgi/image/width=50,format=jpeg/sample.jpg"), options)

      assert served.halted
      assert served.status == 200
    end
  end

  describe "animated sources" do
    @chrome "image/avif,image/webp,image/apng,image/*,*/*;q=0.8"

    defp animated_request(provider, path, accept \\ @chrome) do
      options = build_options(provider: {provider, []})

      :get
      |> conn(path)
      |> Plug.Conn.put_req_header("accept", accept)
      |> Image.Plug.call(options)
    end

    # The number of frames in a response, and the size of its first.
    defp frames_and_size(conn) do
      image = Image.from_binary!(conn.resp_body, pages: :all)
      frame_height = Image.Plug.Pipeline.Frames.frame_height(image)
      {div(Image.height(image), frame_height), {Image.width(image), frame_height}}
    end

    defp content_type(conn) do
      [content_type | _] = Plug.Conn.get_resp_header(conn, "content-type")
      content_type
    end

    test "GIF and WebP output keep every frame, resized" do
      for {provider, path} <- [
            {Image.Plug.Provider.Cloudinary, "/demo/image/upload/w_100/animated.webp"},
            {Image.Plug.Provider.Imgix, "/animated.webp?w=100"},
            {Image.Plug.Provider.ImageKit, "/tr:w-100/animated.webp"},
            {Image.Plug.Provider.Cloudflare,
             "/cdn-cgi/image/width=100,format=webp/animated.webp"},
            {Image.Plug.Provider.Cloudflare, "/cdn-cgi/image/width=100,format=auto/animated.webp"}
          ] do
        conn = animated_request(provider, path)
        assert conn.status == 200, path
        assert content_type(conn) == "image/webp", path
        assert frames_and_size(conn) == {12, {100, 100}}, path
      end
    end

    test "a format that cannot animate gets the first frame" do
      for {provider, path} <- [
            {Image.Plug.Provider.Cloudinary, "/demo/image/upload/w_100,f_png/animated.webp"},
            {Image.Plug.Provider.Cloudinary, "/demo/image/upload/w_100,f_avif/animated.webp"},
            {Image.Plug.Provider.Cloudflare, "/cdn-cgi/image/width=100/animated.webp"}
          ] do
        conn = animated_request(provider, path)
        assert conn.status == 200, path
        assert frames_and_size(conn) == {1, {100, 100}}, path
      end
    end

    test "anim=false, frame=1 and pg_ give one frame" do
      for {provider, path} <- [
            {Image.Plug.Provider.Cloudflare,
             "/cdn-cgi/image/width=100,format=webp,anim=false/animated.webp"},
            {Image.Plug.Provider.Imgix, "/animated.webp?w=100&frame=1"},
            {Image.Plug.Provider.Cloudinary, "/demo/image/upload/w_100,pg_2/animated.webp"},
            {Image.Plug.Provider.Cloudinary, "/demo/image/upload/w_100,pg_0,f_png/animated.webp"}
          ] do
        conn = animated_request(provider, path)
        assert conn.status == 200, path

        assert content_type(conn) ==
                 if(String.contains?(path, "f_png"), do: "image/png", else: "image/webp")

        assert frames_and_size(conn) == {1, {100, 100}}, path
      end
    end

    test "pg_ picks the frame it names" do
      conn =
        animated_request(
          Image.Plug.Provider.Cloudinary,
          "/demo/image/upload/pg_3,f_png/animated.webp"
        )

      {:ok, expected} = Image.open(Path.join(@fixtures, "animated.webp"), page: 2)

      assert {:ok, +0.0, _difference} =
               Image.compare(Image.from_binary!(conn.resp_body), expected)
    end

    test "pg_ past either end keeps the animation" do
      conn =
        animated_request(
          Image.Plug.Provider.Cloudinary,
          "/demo/image/upload/w_100,pg_13/animated.webp"
        )

      assert frames_and_size(conn) == {12, {100, 100}}
    end

    test "a still image has only frame 1" do
      conn =
        animated_request(
          Image.Plug.Provider.Cloudinary,
          "/demo/image/upload/w_100,pg_1/landscape.jpg"
        )

      assert conn.status == 200

      conn =
        animated_request(
          Image.Plug.Provider.Cloudinary,
          "/demo/image/upload/w_100,pg_2/landscape.jpg"
        )

      assert conn.status == 400
    end
  end
end

defmodule Image.PlugUntrustedLoadersTest do
  # Blocking libvips' untrusted loaders is VM-wide, so these tests run
  # alone rather than beside the async tests.
  use ExUnit.Case, async: false
  import Plug.Test

  @fixtures Path.expand("../../fixtures/images", __DIR__)

  setup do
    :ok = Vix.Vips.block_untrusted_set(true)
    on_exit(fn -> Vix.Vips.block_untrusted_set(false) end)
  end

  test "the :render_error_image placeholder renders with untrusted loaders blocked" do
    assert {:error, _reason} =
             Image.from_svg(~s(<svg xmlns="http://www.w3.org/2000/svg" width="4" height="4"/>))

    options =
      Image.Plug.init(
        provider: {Image.Plug.Provider.Cloudflare, []},
        source_resolver: {Image.Plug.SourceResolver.File, root: @fixtures},
        on_error: :render_error_image
      )

    conn =
      conn(:get, "/cdn-cgi/image/width=100/missing.jpg")
      |> Image.Plug.call(options)

    assert conn.status == 200
    assert Plug.Conn.get_resp_header(conn, "x-image-plug-error") == ["source_not_found"]

    {:ok, placeholder} = Image.from_binary(conn.resp_body)
    assert {400, 300, _bands} = Image.shape(placeholder)
  end
end
