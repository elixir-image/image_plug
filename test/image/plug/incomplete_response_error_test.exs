defmodule Image.Plug.IncompleteResponseErrorTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Image.Plug.IncompleteResponseError

  @path "/cdn-cgi/image/format=png/noise.png"
  @request_timeout 3_000

  # Gives a request the time its `x-timeout` header asks for.
  defmodule Timed do
    @behaviour Plug

    @impl Plug
    def init(options) do
      options
    end

    @impl Plug
    def call(conn, options) do
      [timeout] = Plug.Conn.get_req_header(conn, "x-timeout")
      options = Keyword.put(options, :request_timeout, String.to_integer(timeout))
      Image.Plug.call(conn, Image.Plug.init(options))
    end
  end

  # A client that reads nothing until the request has run out of time. The
  # image is too large for the socket buffers, so the server is still sending
  # it then. Bandit and Cowboy (a dependency of Bypass) each end an unfinished
  # response in their own way.
  setup_all do
    root = Path.join(System.tmp_dir!(), "image_plug_noise_#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    pixels = :crypto.strong_rand_bytes(2_000 * 1_500 * 3)

    {:ok, noise} =
      Vix.Vips.Image.new_from_binary(pixels, 2_000, 1_500, 3, :VIPS_FORMAT_UCHAR)

    Image.write!(noise, Path.join(root, "noise.png"))

    renderer = :incomplete_response_renderer
    prefix = [:incomplete_response_test]
    start_supervised!({Image.Plug.Renderer, name: renderer, max_concurrency: 8})

    options = [
      provider: {Image.Plug.Provider.Cloudflare, []},
      source_resolver: {Image.Plug.SourceResolver.File, root: root},
      renderer: renderer,
      telemetry_prefix: prefix,
      on_error: :status_text
    ]

    bandit =
      start_supervised!({Bandit, plug: {Timed, options}, port: 0, startup_log: false})

    {:ok, {_address, bandit_port}} = ThousandIsland.listener_info(bandit)

    {:ok, _pid} = Plug.Cowboy.http(Timed, options, port: 0, ref: __MODULE__.Cowboy)
    on_exit(fn -> Plug.Cowboy.shutdown(__MODULE__.Cowboy) end)

    %{ports: [bandit: bandit_port, cowboy: :ranch.get_port(__MODULE__.Cowboy)], prefix: prefix}
  end

  test "a response cut short by the deadline does not look complete", %{ports: ports} do
    requests =
      for {server, port} <- ports, protocol <- [:http1, :http2], do: {server, port, protocol}

    capture_log(fn ->
      results =
        concurrently(requests, fn {_server, port, protocol} ->
          slow_get(port, protocol)
        end)

      for {{server, _port, protocol}, {status, _size, ending}} <- Enum.zip(requests, results) do
        assert {server, protocol, status, ending} == {server, protocol, 200, :error}
      end
    end)
  end

  test "an HTTP/1.0 client gets the whole body, with its length", %{ports: ports} do
    for {head, body} <-
          concurrently(ports, fn {_server, port} -> slow_http_1_0_get(port) end) do
      assert head =~ ~r/content-length: #{byte_size(body)}(\r|$)/i
      assert {:ok, image} = Image.open(body, fail_on: :error)
      assert {:ok, _average} = Image.average(image)
    end
  end

  test "a cut response emits the :exception telemetry event", %{ports: ports, prefix: prefix} do
    test = self()
    event = prefix ++ [:request, :exception]
    handler = fn _event, _measurements, metadata, _config -> send(test, metadata) end
    :telemetry.attach(__MODULE__, event, handler, nil)
    on_exit(fn -> :telemetry.detach(__MODULE__) end)

    capture_log(fn ->
      requests = for {_server, port} <- ports, protocol <- [:http1, :http2], do: {port, protocol}
      concurrently(requests, fn {port, protocol} -> slow_get(port, protocol) end)

      for _request <- requests do
        assert_receive %{kind: :error, reason: %IncompleteResponseError{tag: :request_timeout}}
      end
    end)
  end

  defp concurrently(requests, fun) do
    requests
    |> Task.async_stream(fun, timeout: :infinity)
    |> Enum.map(fn {:ok, result} -> result end)
  end

  # Reads as far as the status, so the request has begun, and then nothing
  # until its time is up. A machine too busy to encode the first of the image
  # in that time answers with a 504, and the request is made again with more.
  defp slow_get(port, protocol, timeout \\ @request_timeout) do
    {:ok, connection} =
      Mint.HTTP.connect(:http, "127.0.0.1", port,
        protocols: [protocol],
        mode: :passive,
        transport_opts: [recbuf: 8_192]
      )

    headers = [{"x-timeout", Integer.to_string(timeout)}]
    {:ok, connection, _reference} = Mint.HTTP.request(connection, "GET", @path, headers, nil)

    case receive_status(connection, {nil, 0}) do
      {_connection, {504, _size}} ->
        slow_get(port, protocol, timeout * 2)

      {_connection, {504, _size, _ending}} ->
        slow_get(port, protocol, timeout * 2)

      {connection, seen} ->
        Process.sleep(timeout + 500)
        read_on(connection, seen)
    end
  end

  defp receive_status(connection, {nil, 0}) do
    {:ok, connection, responses} = Mint.HTTP.recv(connection, 0, :infinity)
    receive_status(connection, Enum.reduce(responses, {nil, 0}, &see/2))
  end

  defp receive_status(connection, seen) do
    {connection, seen}
  end

  defp receive_response(connection, seen) do
    case Mint.HTTP.recv(connection, 0, 30_000) do
      {:ok, connection, responses} ->
        read_on(connection, Enum.reduce(responses, seen, &see/2))

      {:error, _connection, %Mint.TransportError{reason: :timeout}, _responses} ->
        {:left_waiting, 0, :error}

      {:error, _connection, _reason, responses} ->
        failed(Enum.reduce(responses, seen, &see/2))
    end
  end

  defp read_on(_connection, {_status, _size, _ending} = finished) do
    finished
  end

  defp read_on(connection, seen) do
    receive_response(connection, seen)
  end

  defp failed({_status, _size, _ending} = finished) do
    finished
  end

  defp failed({status, size}) do
    {status, size, :error}
  end

  defp see({:status, _reference, status}, {_status, size}) do
    {status, size}
  end

  defp see({:data, _reference, data}, {status, size}) do
    {status, size + byte_size(data)}
  end

  defp see({:done, _reference}, {status, size}) do
    {status, size, :done}
  end

  defp see({:error, _reference, _reason}, {status, size}) do
    {status, size, :error}
  end

  defp see(_response, seen) do
    seen
  end

  defp slow_http_1_0_get(port, timeout \\ @request_timeout) do
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])

    :ok =
      :gen_tcp.send(
        socket,
        "GET #{@path} HTTP/1.0\r\nhost: localhost\r\nx-timeout: #{timeout}\r\n\r\n"
      )

    {:ok, start} = :gen_tcp.recv(socket, 0, :infinity)

    if start =~ ~r/^HTTP\S+ 504/ do
      slow_http_1_0_get(port, timeout * 2)
    else
      Process.sleep(timeout + 500)

      [head, body] =
        socket
        |> receive_all([start])
        |> String.split("\r\n\r\n", parts: 2)

      {head, body}
    end
  end

  defp receive_all(socket, received) do
    case :gen_tcp.recv(socket, 0, 30_000) do
      {:ok, data} -> receive_all(socket, [received | data])
      {:error, :closed} -> IO.iodata_to_binary(received)
    end
  end
end
