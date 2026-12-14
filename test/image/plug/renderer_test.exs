defmodule Image.Plug.RendererTest do
  use ExUnit.Case, async: true
  doctest Image.Plug.Renderer

  alias Image.Plug.{Error, IncompleteResponseError, Renderer}
  alias Image.Plug.Renderer.Limiter

  import ExUnit.CaptureLog

  # A timeout that is to run out, but not before a task has started on a busy
  # machine.
  @time_to_start 2_000

  # Each test owns its renderer, started from the test's supervisor as
  # a host with `runtime: false` would start it.
  setup context do
    name = :"renderer_#{System.unique_integer([:positive])}"
    max_concurrency = Map.get(context, :max_concurrency, 2)
    start_supervised!({Renderer, name: name, max_concurrency: max_concurrency})
    %{renderer: name}
  end

  # Only the tests of a timeout set one that can run out.
  defp run(fun, renderer, timeout \\ 30_000) do
    Renderer.run(fun, renderer: renderer, timeout: timeout)
  end

  # Without its crash report, the task ends as soon as it starts, which is
  # when a caller that monitors it too late sees no process at all.
  defp quiet_exit do
    Logger.put_process_level(self(), :none)
    exit(:boom)
  end

  defp stats(renderer) do
    renderer
    |> Renderer.limiter()
    |> Limiter.stats()
  end

  # Polls until the limiter reports no active slot: a killed task frees
  # its slot asynchronously.
  defp eventually_idle(renderer, attempts \\ 1_000) do
    cond do
      stats(renderer).active == 0 ->
        :ok

      attempts == 0 ->
        flunk("renderer still has active slots: #{inspect(stats(renderer))}")

      true ->
        Process.sleep(10)
        eventually_idle(renderer, attempts - 1)
    end
  end

  test "returns a buffered body", %{renderer: renderer} do
    assert {:ok, {:bytes, "abc"}, "image/png", [{"x", "y"}]} =
             run(fn -> {:ok, {:bytes, "abc"}, "image/png", [{"x", "y"}]} end, renderer)

    eventually_idle(renderer)
  end

  test "streams a body that is produced in the task", %{renderer: renderer} do
    test = self()

    fun = fn ->
      stream =
        Stream.map(1..3, fn n ->
          send(test, {:produced_in, self()})
          "chunk#{n}"
        end)

      {:ok, {:stream, stream}, "image/webp", []}
    end

    assert {:ok, {:stream, stream}, "image/webp", []} = run(fun, renderer)
    assert Enum.to_list(stream) == ["chunk1", "chunk2", "chunk3"]

    assert_received {:produced_in, producer}
    refute producer == self()
    eventually_idle(renderer)
  end

  test "passes a render's own error through", %{renderer: renderer} do
    error = Error.new(:pipeline_failed, "nope")
    assert {:error, ^error} = run(fn -> {:error, error} end, renderer)
  end

  test "reports a raise as :pipeline_failed without crashing the caller", %{renderer: renderer} do
    assert {:error, %Error{tag: :pipeline_failed, details: %{reason: "boom"}}} =
             run(fn -> raise "boom" end, renderer)

    eventually_idle(renderer)
  end

  test "reports a task that exits as :pipeline_failed", %{renderer: renderer} do
    assert {:error, %Error{tag: :pipeline_failed}} = run(fn -> exit(:gone) end, renderer)
  end

  describe "load/2" do
    defp load(fun, renderer, timeout \\ 30_000) do
      Renderer.load(fun, renderer: renderer, timeout: timeout)
    end

    test "returns what the function returns, from a task", %{renderer: renderer} do
      assert {:loaded, pid} = load(fn -> {:loaded, self()} end, renderer)
      refute pid == self()
    end

    @tag max_concurrency: 1
    test "takes no slot", %{renderer: renderer} do
      render = fn ->
        {:ok, {:bytes, inspect(load(fn -> stats(renderer).active end, renderer))}, "a/b", []}
      end

      assert {:ok, {:bytes, "1"}, _type, _headers} = run(render, renderer)
      assert load(fn -> stats(renderer).active end, renderer) == 0
    end

    test "kills a load that outlives the timeout, and leaves no message", %{renderer: renderer} do
      test = self()

      slow = fn ->
        send(test, {:loading_in, self()})
        Process.sleep(:infinity)
      end

      for timeout <- [@time_to_start, 0, -5] do
        assert {:error, %Error{tag: :request_timeout}} = load(slow, renderer, timeout)
      end

      assert_received {:loading_in, pid}
      monitor = Process.monitor(pid)
      assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}
      assert load(fn -> :next end, renderer) == :next
    end

    test "reports a raise, a throw or an exit as :internal", %{renderer: renderer} do
      capture_log(fn ->
        for failing <- [fn -> raise "boom" end, fn -> throw(:boom) end, fn -> exit(:boom) end] do
          assert {:error, %Error{tag: :internal, details: %{reason: reason}}} =
                   load(failing, renderer)

          assert reason =~ "boom"
        end
      end)
    end

    test "reports the reason of a task that ends at once", %{renderer: renderer} do
      capture_log(fn ->
        for _attempt <- 1..200 do
          assert {:error, %Error{details: %{reason: reason}}} =
                   load(&quiet_exit/0, renderer)

          assert reason =~ "boom"
        end
      end)
    end

    test "returns :internal when the renderer is not running" do
      assert {:error, %Error{tag: :internal}} = load(fn -> :ok end, :no_such_renderer)
    end
  end

  test "reports the reason of a render that ends at once", %{renderer: renderer} do
    capture_log(fn ->
      for _attempt <- 1..200 do
        assert {:error, %Error{tag: :pipeline_failed, details: %{reason: reason}}} =
                 run(&quiet_exit/0, renderer, 1_000)

        assert reason =~ "boom"
      end
    end)
  end

  test "times out a slow render with :request_timeout and frees its slot", %{renderer: renderer} do
    slow = fn ->
      Process.sleep(500)
      {:ok, {:bytes, "late"}, "image/png", []}
    end

    assert {:error, %Error{tag: :request_timeout}} = run(slow, renderer, 50)
    eventually_idle(renderer)
  end

  test "answers :request_timeout, not :overloaded, when no time is left", %{renderer: renderer} do
    test = self()

    assert {:error, %Error{tag: :request_timeout}} =
             run(
               fn ->
                 send(test, :ran)
                 {:ok, {:bytes, ""}, "image/png", []}
               end,
               renderer,
               0
             )

    refute_receive :ran, 50
    assert %{active: 0} = stats(renderer)
  end

  @tag max_concurrency: 1
  test "answers :overloaded when no slot frees in time", %{renderer: renderer} do
    test = self()

    blocker =
      spawn(fn ->
        run(
          fn ->
            send(test, :holding)

            receive do
              :release -> {:ok, {:bytes, ""}, "image/png", []}
            end
          end,
          renderer,
          5_000
        )
      end)

    assert_receive :holding

    assert {:error, %Error{tag: :overloaded}} =
             run(fn -> {:ok, {:bytes, ""}, "image/png", []} end, renderer, @time_to_start)

    Process.exit(blocker, :kill)
  end

  @tag max_concurrency: 1
  test "runs queued renders once a slot frees", %{renderer: renderer} do
    test = self()

    spawn(fn ->
      result =
        run(
          fn ->
            send(test, :holding)
            Process.sleep(100)
            {:ok, {:bytes, "first"}, "image/png", []}
          end,
          renderer
        )

      send(test, {:first, result})
    end)

    assert_receive :holding

    assert {:ok, {:bytes, "second"}, _, _} =
             run(fn -> {:ok, {:bytes, "second"}, "image/png", []} end, renderer)

    assert_receive {:first, {:ok, {:bytes, "first"}, _, _}}
  end

  test "ends the task when the caller exits mid-stream", %{renderer: renderer} do
    test = self()

    caller =
      spawn(fn ->
        {:ok, {:stream, stream}, _, _} =
          run(
            fn -> {:ok, {:stream, Stream.repeatedly(fn -> "x" end)}, "image/png", []} end,
            renderer
          )

        stream
        |> Stream.take(1)
        |> Stream.run()

        send(test, :streaming)

        receive do
          :never -> :ok
        end
      end)

    assert_receive :streaming
    Process.exit(caller, :kill)
    eventually_idle(renderer)
  end

  test "cuts a stream short at the deadline", %{renderer: renderer} do
    slow_stream =
      Stream.map(1..1_000, fn n ->
        Process.sleep(40)
        "chunk#{n}"
      end)

    assert {:ok, {:stream, stream}, _, _} =
             run(
               fn -> {:ok, {:stream, slow_stream}, "image/png", []} end,
               renderer,
               @time_to_start
             )

    log =
      capture_log(fn ->
        assert %IncompleteResponseError{tag: :request_timeout, plug_status: 408} =
                 assert_raise(IncompleteResponseError, fn -> Enum.to_list(stream) end)
      end)

    assert log =~ ":request_timeout ran out while streaming"
    eventually_idle(renderer)
  end

  # A chunk is always waiting for a client that is slower than the encoder.
  test "cuts a stream short at the deadline for a slow client", %{renderer: renderer} do
    fast_stream = Stream.map(1..1_000, fn n -> "chunk#{n}" end)

    assert {:ok, {:stream, stream}, _, _} =
             run(
               fn -> {:ok, {:stream, fast_stream}, "image/png", []} end,
               renderer,
               @time_to_start
             )

    capture_log(fn ->
      assert_raise IncompleteResponseError, ~r/:request_timeout ran out/, fn ->
        Enum.each(stream, fn _chunk -> Process.sleep(40) end)
      end
    end)

    eventually_idle(renderer)
  end

  test "frees the slot at the deadline while the client holds up the connection", context do
    fast_stream = Stream.repeatedly(fn -> "chunk" end)

    render = fn -> {:ok, {:stream, fast_stream}, "image/png", []} end

    assert {:ok, {:stream, stream}, _, _} = run(render, context.renderer, @time_to_start)

    for "chunk" <- Stream.take(stream, 1) do
      eventually_idle(context.renderer)
    end
  end

  test "delivers a stream that the client has had all of at the deadline", %{renderer: renderer} do
    assert {:ok, {:stream, stream}, _, _} =
             run(fn -> {:ok, {:stream, ["only"]}, "image/png", []} end, renderer, @time_to_start)

    sent =
      Enum.map(stream, fn chunk ->
        Process.sleep(@time_to_start + 100)
        chunk
      end)

    assert sent == ["only"]
  end

  test "raises in a stream whose encode fails part-way", %{renderer: renderer} do
    test = self()
    failing = Stream.map(["first", :fail], &chunk_or_raise/1)

    assert {:ok, {:stream, stream}, _, _} =
             run(fn -> {:ok, {:stream, failing}, "image/png", []} end, renderer)

    log =
      capture_log(fn ->
        assert %IncompleteResponseError{tag: :pipeline_failed, plug_status: 500} =
                 assert_raise(IncompleteResponseError, fn ->
                   Enum.each(stream, &send(test, {:chunk, &1}))
                 end)
      end)

    assert_received {:chunk, "first"}
    assert log =~ "mid-stream"
    eventually_idle(renderer)
    refute_received {_tag, {:error, _}}
  end

  defp chunk_or_raise(:fail) do
    raise("mid-stream")
  end

  defp chunk_or_raise(chunk) do
    chunk
  end

  test "answers an encode that gives no first chunk with an error", %{renderer: renderer} do
    late = Stream.map(["late"], fn _chunk -> Process.sleep(:infinity) end)
    failing = Stream.map([:fail], &chunk_or_raise/1)

    for {stream, tag, timeout} <- [
          {late, :request_timeout, 100},
          {failing, :pipeline_failed, 30_000},
          {[], :pipeline_failed, 30_000}
        ] do
      assert {:error, %Error{tag: ^tag}} =
               run(fn -> {:ok, {:stream, stream}, "image/webp", []} end, renderer, timeout)
    end

    eventually_idle(renderer)
  end

  describe ":on_complete" do
    defp reporting(test) do
      fn body, content_type, headers ->
        send(test, {:completed, IO.iodata_to_binary(body), content_type, headers})
      end
    end

    test "receives a buffered body", %{renderer: renderer} do
      assert {:ok, {:bytes, "abc"}, _, _} =
               Renderer.run(fn -> {:ok, {:bytes, "abc"}, "image/png", [{"x", "y"}]} end,
                 renderer: renderer,
                 timeout: 30_000,
                 on_complete: reporting(self())
               )

      assert_receive {:completed, "abc", "image/png", [{"x", "y"}]}
    end

    test "receives the whole of a streamed body once it is delivered", %{renderer: renderer} do
      fun = fn -> {:ok, {:stream, ["a", "b", "c"]}, "image/webp", []} end

      assert {:ok, {:stream, stream}, _, _} =
               Renderer.run(fun,
                 renderer: renderer,
                 timeout: 30_000,
                 on_complete: reporting(self())
               )

      refute_received {:completed, _, _, _}
      assert Enum.join(stream) == "abc"
      assert_receive {:completed, "abc", "image/webp", []}
    end

    test "is not called for an error or a stream cut short", %{renderer: renderer} do
      options = [renderer: renderer, timeout: @time_to_start, on_complete: reporting(self())]

      assert {:error, _} =
               Renderer.run(fn -> {:error, Error.new(:pipeline_failed, "x")} end, options)

      slow = Stream.map(1..1_000, fn n -> Process.sleep(40) && "c#{n}" end)

      {:ok, {:stream, stream}, _, _} =
        Renderer.run(fn -> {:ok, {:stream, slow}, "image/png", []} end, options)

      capture_log(fn ->
        assert_raise IncompleteResponseError, fn -> Stream.run(stream) end
      end)

      refute_receive {:completed, _, _, _}, 100
    end

    test "a raise in it does not affect the response", %{renderer: renderer} do
      assert {:ok, {:bytes, "abc"}, _, _} =
               Renderer.run(fn -> {:ok, {:bytes, "abc"}, "image/png", []} end,
                 renderer: renderer,
                 timeout: 30_000,
                 on_complete: fn _, _, _ -> raise "cache down" end
               )

      eventually_idle(renderer)
    end
  end

  test "returns :internal when the renderer is not running" do
    assert {:error, %Error{tag: :internal, message: message}} =
             run(fn -> {:ok, {:bytes, ""}, "image/png", []} end, :no_such_renderer)

    assert message =~ "not running"
  end
end
