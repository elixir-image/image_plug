defmodule Image.Plug.SourceResolver.HTTPTest do
  use ExUnit.Case, async: false

  alias Image.Plug.{Error, Source}
  alias Image.Plug.SourceResolver.HTTP

  @fixture Path.expand("../../../fixtures/images/sample.jpg", __DIR__)

  @svg ~s(<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"></svg>)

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

  test "opens a JPEG shrunk by the factor :shrink gives", %{bypass: bypass, port: port} do
    bytes = File.read!(Path.join(Path.dirname(@fixture), "landscape.jpg"))

    Bypass.expect_once(bypass, "GET", "/landscape.jpg", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("image/jpeg")
      |> Plug.Conn.resp(200, bytes)
    end)

    {:ok, source} = Source.url("http://localhost:#{port}/landscape.jpg")
    shrink = fn header -> Image.width(header) / 100 end

    assert {:ok, image, _meta} = HTTP.load(source, allowed_hosts: ["localhost"], shrink: shrink)
    assert {Image.width(image), Image.height(image)} == {250, 166}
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

  describe "a source that is cut short at the upstream" do
    test "is refused, unless :fail_on is :none", %{bypass: bypass, port: port} do
      image = Image.open!(Path.expand("../../../fixtures/images/landscape.jpg", __DIR__))

      for suffix <- [".jpg", ".png", ".gif"] do
        bytes = Image.write!(image, :memory, suffix: suffix)
        half = binary_part(bytes, 0, div(byte_size(bytes), 2))
        Bypass.expect(bypass, "GET", "/cut#{suffix}", &Plug.Conn.resp(&1, 200, half))
        {:ok, source} = Source.url("http://localhost:#{port}/cut#{suffix}")

        assert {:error, %Error{tag: :unsupported_source_format}} = read(source, [])
        assert read(source, fail_on: :none) == :ok
      end
    end

    defp read(source, options) do
      with {:ok, image, _meta} <- HTTP.load(source, [allowed_hosts: ["localhost"]] ++ options) do
        Image.Plug.SourceFormat.ensure_readable(image)
      end
    end

    test "rejects an unknown :fail_on without a request", %{port: port} do
      {:ok, source} = Source.url("http://localhost:#{port}/sample.jpg")
      assert {:error, %Error{tag: :invalid_option}} = read(source, fail_on: :never)
    end
  end

  test "a body that is not an image is not a fetch error", %{bypass: bypass, port: port} do
    Bypass.expect(bypass, &Plug.Conn.resp(&1, 200, "<html>Not found</html>"))
    {:ok, source} = Source.url("http://localhost:#{port}/sample.jpg")

    assert {:error, %Error{tag: :unsupported_source_format}} =
             HTTP.load(source, allowed_hosts: ["localhost"])
  end

  describe "a mistake in the host's setup" do
    test "is an :internal error when Image.Supervisor is not running", %{port: port} do
      :ok = Supervisor.terminate_child(Image.Supervisor, Image.TaskSupervisor)

      on_exit(fn ->
        {:ok, _pid} = Supervisor.restart_child(Image.Supervisor, Image.TaskSupervisor)
      end)

      {:ok, source} = Source.url("http://localhost:#{port}/sample.jpg")

      assert {:error, %Error{tag: :internal, message: message}} =
               HTTP.load(source, allowed_hosts: ["localhost"])

      assert message =~ "Image.Supervisor"
    end

    test "names a wrong :timeout", %{port: port} do
      {:ok, source} = Source.url("http://localhost:#{port}/sample.jpg")

      for timeout <- [-1, "5000", nil] do
        assert {:error, %Error{tag: :invalid_option, message: message}} =
                 HTTP.load(source, allowed_hosts: ["localhost"], timeout: timeout)

        assert message =~ ":timeout"
      end
    end
  end

  describe "an upstream that fails" do
    test "is asked once when it answers with an error", %{bypass: bypass, port: port} do
      for status <- [404, 429, 500, 503] do
        Bypass.expect_once(bypass, "GET", "/#{status}.jpg", fn conn ->
          Plug.Conn.resp(conn, status, "")
        end)

        {:ok, source} = Source.url("http://localhost:#{port}/#{status}.jpg")

        assert {:error, %Error{tag: :source_fetch_error}} =
                 HTTP.load(source, allowed_hosts: ["localhost"])
      end
    end

    test "is given :timeout to answer" do
      # The system completes the connection, and nothing ever answers.
      {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false])
      {:ok, port} = :inet.port(socket)
      {:ok, source} = Source.url("http://localhost:#{port}/sample.jpg")
      started = System.monotonic_time(:millisecond)

      assert {:error, %Error{tag: :source_fetch_error}} =
               HTTP.load(source, allowed_hosts: ["localhost"], timeout: 100)

      assert {:ok, seed} = HTTP.etag_seed(source, allowed_hosts: ["localhost"], timeout: 100)
      assert is_binary(seed)
      assert System.monotonic_time(:millisecond) - started < 2_000
    end

    test "is asked again, once, when it closes the connection" do
      {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false])
      {:ok, port} = :inet.port(socket)
      {:ok, source} = Source.url("http://localhost:#{port}/sample.jpg")
      test = self()

      serve = fn answers ->
        spawn_link(fn ->
          for answer <- answers do
            {:ok, connection} = :gen_tcp.accept(socket)
            {:ok, _request} = :gen_tcp.recv(connection, 0)
            send(test, :asked)
            :ok = :gen_tcp.send(connection, answer)
            :gen_tcp.close(connection)
          end
        end)
      end

      bytes = File.read!(@fixture)
      headers = "HTTP/1.1 200 OK\r\ncontent-length: #{byte_size(bytes)}\r\n\r\n"
      serve.(["", headers <> bytes])
      assert {:ok, _image, _meta} = HTTP.load(source, allowed_hosts: ["localhost"])
      assert_received :asked
      assert_received :asked

      serve.(["", "", headers <> bytes])

      assert {:error, %Error{tag: :source_fetch_error}} =
               HTTP.load(source, allowed_hosts: ["localhost"])

      assert_received :asked
      assert_received :asked
      refute_received :asked
    end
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

  # The allowed host is `localhost`; `127.0.0.1` stands for an internal
  # one that only a redirect can name.
  describe "a redirect" do
    setup do
      %{internal: Bypass.open()}
    end

    test "to a host that is not allowed is refused without a request to it",
         %{bypass: bypass, port: port, internal: internal} do
      redirect(bypass, "GET", "/a.jpg", "http://127.0.0.1:#{internal.port}/b.jpg")
      redirect(bypass, "HEAD", "/a.jpg", "http://127.0.0.1:#{internal.port}/b.jpg")

      {:ok, source} = Source.url("http://localhost:#{port}/a.jpg")

      assert {:error, %Error{tag: :invalid_option, details: %{host: "127.0.0.1"}}} =
               HTTP.load(source, allowed_hosts: ["localhost"])

      assert HTTP.etag_seed(source, allowed_hosts: ["localhost"]) ==
               {:ok, :crypto.hash(:sha256, "http://localhost:#{port}/a.jpg")}
    end

    test "is refused for every redirect status",
         %{bypass: bypass, port: port, internal: internal} do
      for status <- [301, 302, 303, 307, 308] do
        redirect(bypass, "GET", "/a.jpg", "http://127.0.0.1:#{internal.port}/b.jpg", status)
        {:ok, source} = Source.url("http://localhost:#{port}/a.jpg")

        assert {:error, %Error{tag: :invalid_option}} =
                 HTTP.load(source, allowed_hosts: ["localhost"])
      end
    end

    test "is refused at a later hop", %{bypass: bypass, port: port, internal: internal} do
      redirect(bypass, "GET", "/a.jpg", "/b.jpg")
      redirect(bypass, "GET", "/b.jpg", "//127.0.0.1:#{internal.port}/c.jpg")
      {:ok, source} = Source.url("http://localhost:#{port}/a.jpg")

      assert {:error, %Error{tag: :invalid_option, details: %{host: "127.0.0.1"}}} =
               HTTP.load(source, allowed_hosts: ["localhost"])
    end

    test "to a URL that cannot be fetched is an error", %{bypass: bypass, port: port} do
      for location <- [
            "http://localhost:0/b.jpg",
            "file:///etc/passwd",
            "ftp://localhost/b.jpg",
            "http:///b.jpg"
          ],
          allowed_hosts <- [["localhost"], :any] do
        redirect(bypass, "GET", "/a.jpg", location)
        redirect(bypass, "HEAD", "/a.jpg", location)
        {:ok, source} = Source.url("http://localhost:#{port}/a.jpg")

        assert {:error, %Error{tag: :invalid_option}} =
                 HTTP.load(source, allowed_hosts: allowed_hosts)

        assert {:ok, _seed} = HTTP.etag_seed(source, allowed_hosts: allowed_hosts)
      end
    end

    test "on the same host is followed", %{bypass: bypass, port: port} do
      redirect(bypass, "GET", "/a.jpg", "/sample.jpg")
      redirect(bypass, "HEAD", "/a.jpg", "/sample.jpg")
      serve(bypass, "GET", [{"etag", ~s("v1")}])
      url = "http://localhost:#{port}/a.jpg"
      seed = load_seed(url)

      serve(bypass, "HEAD", [{"etag", ~s("v1")}])
      {:ok, source} = Source.url(url)

      assert HTTP.etag_seed(source, allowed_hosts: ["localhost"]) == {:ok, seed}
      refute seed == :crypto.hash(:sha256, url)
    end

    test "to another allowed host, or to any with :any, is followed",
         %{bypass: bypass, port: port, internal: other} do
      for allowed_hosts <- [["localhost", "127.0.0.1"], :any] do
        redirect(bypass, "GET", "/a.jpg", "http://127.0.0.1:#{other.port}/sample.jpg")
        serve(other, "GET", [])
        {:ok, source} = Source.url("http://localhost:#{port}/a.jpg")

        assert {:ok, _image, %{content_type: "image/jpeg"}} =
                 HTTP.load(source, allowed_hosts: allowed_hosts)
      end
    end
  end

  describe "a URL that cannot be fetched" do
    test "is an error from load/2 and etag_seed/2" do
      for url <- [
            "http://localhost:99999/a.png",
            "http://localhost:0/a.png",
            "ftp://localhost/a.png",
            "http:///a.png",
            "http://local host/a.png",
            "http://localhost/a b.png",
            "http://localhost/a\r\nX: 1"
          ],
          allowed_hosts <- [["localhost"], :any] do
        source = %Source{kind: :url, ref: url}

        assert {:error, %Error{tag: :invalid_option}} =
                 HTTP.load(source, allowed_hosts: allowed_hosts)

        assert {:error, %Error{tag: :invalid_option}} =
                 HTTP.etag_seed(source, allowed_hosts: allowed_hosts)
      end
    end

    test "is a 400 through the plug when a draw layer names it" do
      options =
        Image.Plug.init(
          provider: {Image.Plug.Provider.Cloudflare, []},
          on_error: :status_text,
          source_resolver:
            {Image.Plug.SourceResolver.Composite,
             file: [root: Path.dirname(@fixture)], http: [allowed_hosts: ["localhost"]]}
        )

      draw = "draw=url(http%3A%2F%2Flocalhost%3A99999%2Fa.png)"
      conn = Plug.Test.conn(:get, "/cdn-cgi/image/width=50,#{draw}/sample.jpg")

      assert Image.Plug.call(conn, options).status == 400
    end
  end

  # `Bypass.stub/4`, as a redirect that is refused early is not requested.
  defp redirect(bypass, method, path, location, status \\ 302) do
    Bypass.stub(bypass, method, path, fn conn ->
      conn
      |> Plug.Conn.put_resp_header("location", location)
      |> Plug.Conn.resp(status, "")
    end)
  end

  describe ":allowed_formats" do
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

defmodule Image.Plug.SourceResolver.HTTPDefaultOptionsTest do
  # Sets Req's default options, which every request shares.
  use ExUnit.Case, async: false

  alias Image.Plug.Source
  alias Image.Plug.SourceResolver.HTTP

  @fixture Path.expand("../../../fixtures/images/sample.jpg", __DIR__)

  setup do
    defaults = Req.default_options()
    on_exit(fn -> Req.default_options(defaults) end)
  end

  test "works beside a host's own Finch pool or connect options" do
    bypass = Bypass.open()
    bytes = File.read!(@fixture)
    Bypass.expect(bypass, &Plug.Conn.resp(&1, 200, bytes))
    start_supervised!({Finch, name: __MODULE__.Finch})
    {:ok, source} = Source.url("http://localhost:#{bypass.port}/sample.jpg")

    for defaults <- [[finch: [name: __MODULE__.Finch]], [connect_options: [timeout: 2_000]]] do
      Req.default_options(defaults)

      assert {:ok, _image, _meta} = HTTP.load(source, allowed_hosts: ["localhost"])
      assert {:ok, _seed} = HTTP.etag_seed(source, allowed_hosts: ["localhost"])
    end
  end
end
