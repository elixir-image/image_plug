defmodule Image.Plug.Renderer do
  @moduledoc """
  Runs libvips work outside the request process, under a concurrency
  limit and a deadline.

  `Image.Plug` hands each render (the pipeline, the encode and the
  enumeration of the encoded stream) to `run/2`, which executes it in
  a task under this supervisor. The task first takes a slot from an
  `Image.Plug.Renderer.Limiter`, so at most `:max_concurrency` renders
  run at once and the rest wait their turn. The encoded body is sent
  back to the request process one chunk at a time, each acknowledged
  before the next is produced, so the response still streams and a
  slow client cannot make the task buffer the whole image.

  The request's `:request_timeout` covers loading the source, waiting
  for a slot, rendering, and streaming the body:

  * a request still waiting when the time runs out gets a 503
    (`:overloaded`) with a `retry-after` header.

  * a render still running gets a 504 (`:request_timeout`) and its
    task is killed, which frees its slot.

  * a body still streaming is cut short. Its status line has already
    been sent, so the stream raises an
    `Image.Plug.IncompleteResponseError`, with which `Image.Plug` aborts
    the response. Its slot is freed at once, even while the client holds
    up the connection.

  A render that raises is reported as `:pipeline_failed` instead of
  crashing the connection process, and so is an encode that fails before
  its first byte. One that fails later cuts the body short. A client that
  disconnects ends its task at the next chunk.

  ### Loading sources

  `Image.Plug` also hands every call to its source resolver to `load/2`,
  which runs it in a task under the same deadline. A load takes no slot,
  so requests waiting for a slow upstream do not hold back renders.

  ### Supervision

  The `:image_plug` application starts a renderer named
  `Image.Plug.Renderer` under its own supervisor, with
  `:max_concurrency` taken from `config :image_plug, :max_concurrency`
  (default `System.schedulers_online/0`). A host that wants to own the
  process lists it in its own supervision tree and sets the
  dependency to `runtime: false` so the application does not also
  start one:

      # mix.exs
      {:image_plug, "~> 0.5", runtime: false}

      # application.ex
      children = [
        {Image.Plug.Renderer, max_concurrency: 8},
        MyAppWeb.Endpoint
      ]

  A renderer under another name is chosen per mount with
  `Image.Plug`'s `:renderer` option. The renderer has no start-order
  dependency of its own, but it must be running before the endpoint
  that mounts `Image.Plug` serves requests. `Image.Plug.SourceResolver.HTTP`
  has two, which a host with `runtime: false` starts too: see its
  documentation.

  """

  use Supervisor

  alias Image.Plug.{Error, IncompleteResponseError}
  alias Image.Plug.Renderer.Limiter

  require Logger

  @default_name __MODULE__

  @typedoc "A render's result, as returned by the function given to `run/2`."
  @type result ::
          {:ok, {:stream, Enumerable.t()} | {:bytes, iodata()}, String.t(),
           [{String.t(), String.t()}]}
          | {:error, Error.t()}

  @typedoc "Options accepted by `start_link/1` and `child_spec/1`."
  @type option :: {:name, atom()} | {:max_concurrency, pos_integer()}

  @doc """
  Starts a renderer.

  ### Arguments

  * `options` is a keyword list.

  ### Options

  * `:name` — the renderer's name, an atom. Defaults to
    `Image.Plug.Renderer`.

  * `:max_concurrency` — the most renders that may run at once.
    Defaults to `config :image_plug, :max_concurrency`, or
    `System.schedulers_online/0` when that is not set.

  ### Returns

  * `{:ok, pid}`, or

  * `{:error, reason}` as for `Supervisor.start_link/3`.

  ### Example

      iex> {:ok, pid} = Image.Plug.Renderer.start_link(name: :doc_renderer, max_concurrency: 2)
      iex> is_pid(pid)
      true

  """
  @spec start_link([option()]) :: Supervisor.on_start()
  def start_link(options \\ []) do
    name = Keyword.get(options, :name, @default_name)
    Supervisor.start_link(__MODULE__, Keyword.put(options, :name, name), name: name)
  end

  @doc """
  Returns a child specification for a renderer, so a host can start
  one in its own supervision tree.

  ### Arguments

  * `options` is a keyword list of options.

  ### Options

  * `:name` — the renderer's name, used as the child's id. Defaults to
    `Image.Plug.Renderer`.

  * `:max_concurrency` — the most renders that may run at once.
    Defaults to `config :image_plug, :max_concurrency`, or
    `System.schedulers_online/0` when that is not set.

  ### Returns

  * A `t:Supervisor.child_spec/0` whose id is the renderer's name.

  ### Example

      iex> Image.Plug.Renderer.child_spec(name: :my_renderer).id
      :my_renderer

  """
  @spec child_spec([option()]) :: Supervisor.child_spec()
  def child_spec(options) do
    name = Keyword.get(options, :name, @default_name)

    %{
      id: name,
      start: {__MODULE__, :start_link, [options]},
      type: :supervisor
    }
  end

  @impl Supervisor
  def init(options) do
    name = Keyword.fetch!(options, :name)

    # Every render needs a renderer, so its start is the one place that
    # runs at startup whether the application or the host owns it.
    :ok = Image.Plug.Cache.store_rendering_version()
    :ok = Image.Plug.Capabilities.probe()

    max_concurrency =
      Keyword.get_lazy(options, :max_concurrency, fn ->
        Application.get_env(:image_plug, :max_concurrency, System.schedulers_online())
      end)

    children = [
      {Task.Supervisor, name: task_supervisor(name)},
      {Limiter, name: limiter(name), max_concurrency: max_concurrency}
    ]

    # A restarted limiter starts with no slots held, so the tasks it
    # was counting are stopped with it.
    Supervisor.init(children, strategy: :one_for_all)
  end

  @doc """
  Runs a render in a task under a renderer, within a deadline.

  ### Arguments

  * `fun` is a zero-arity function that does the libvips work and
    returns a `t:result/0`. It runs in the task, not in the caller.

  * `options` is a keyword list.

  ### Options

  * `:timeout` (required) — milliseconds the caller allows for waiting
    for a slot, rendering and streaming the body.

  * `:renderer` — the renderer's name. Defaults to
    `Image.Plug.Renderer`.

  * `:on_complete` — a three-arity function called in the task with
    the whole body (as iodata), the content type and the headers, once
    the body has been delivered in full. It is not called for an
    error, a body cut short by the deadline, or a caller that went
    away, and a raise inside it is logged without affecting the
    response. `Image.Plug` uses it to fill its derivative cache.

  ### Returns

  * `{:ok, {:bytes, iodata}, content_type, headers}` for a buffered
    body, or

  * `{:ok, {:stream, stream}, content_type, headers}` for a streamed
    body, once its first chunk is ready. `stream` must be enumerated in
    the calling process; each chunk is produced by the task as the
    previous one is taken. It raises an
    `Image.Plug.IncompleteResponseError` if the body cannot be finished,
    or

  * `{:error, %Image.Plug.Error{}}` — the render's own error,
    `:pipeline_failed` when it raised or its task crashed,
    `:overloaded` when no slot was free before the deadline,
    `:request_timeout` when the render did not finish in time, or
    `:internal` when the renderer is not running.

  ### Example

      iex> {:ok, _} = Image.Plug.Renderer.start_link(name: :doc_run, max_concurrency: 1)
      iex> Image.Plug.Renderer.run(fn -> {:ok, {:bytes, "abc"}, "text/plain", []} end,
      ...>   renderer: :doc_run, timeout: 1_000)
      {:ok, {:bytes, "abc"}, "text/plain", []}

  """
  @spec run((-> result()), keyword()) :: result()
  def run(fun, options) when is_function(fun, 0) and is_list(options) do
    renderer = Keyword.get(options, :renderer, @default_name)
    timeout = Keyword.fetch!(options, :timeout)
    deadline = System.monotonic_time(:millisecond) + timeout

    tag = make_ref()
    caller = self()
    on_complete = Keyword.get(options, :on_complete)
    work = fn -> work(caller, tag, deadline, limiter(renderer), fun, on_complete) end

    with :ok <- time_left(timeout),
         {:ok, task_supervisor} <- running(renderer),
         {:ok, pid, monitor} <- start_task(task_supervisor, work) do
      task = %{pid: pid, monitor: monitor, tag: tag, deadline: deadline}
      await(task, timeout, :starting)
    end
  end

  @doc """
  Runs a function that loads a source in a task under a renderer, within
  a deadline and without taking a render slot.

  ### Arguments

  * `fun` is a zero-arity function. It runs in the task, not in the
    caller.

  * `options` is a keyword list.

  ### Options

  * `:timeout` (required) — milliseconds the caller allows. The task is
    killed when they run out.

  * `:renderer` — the renderer's name. Defaults to
    `Image.Plug.Renderer`.

  ### Returns

  * whatever `fun` returns, or

  * `{:error, %Image.Plug.Error{}}` — `:request_timeout` when `fun` did
    not return in time, or `:internal` when it raised or exited, or when
    the renderer is not running.

  ### Examples

      iex> {:ok, _} = Image.Plug.Renderer.start_link(name: :doc_load)
      iex> Image.Plug.Renderer.load(fn -> {:ok, :source} end, renderer: :doc_load, timeout: 1_000)
      {:ok, :source}
      iex> {:error, error} =
      ...>   Image.Plug.Renderer.load(fn -> Process.sleep(:infinity) end,
      ...>     renderer: :doc_load,
      ...>     timeout: 10
      ...>   )
      iex> error.tag
      :request_timeout

  """
  @spec load((-> loaded), keyword()) :: loaded | {:error, Error.t()} when loaded: term()
  def load(fun, options) when is_function(fun, 0) and is_list(options) do
    renderer = Keyword.get(options, :renderer, @default_name)
    timeout = Keyword.fetch!(options, :timeout)

    tag = make_ref()
    caller = self()
    work = fn -> send(caller, {tag, {:loaded, load_in_task(fun)}}) end

    with {:ok, task_supervisor} <- running(renderer),
         {:ok, pid, monitor} <- start_task(task_supervisor, work) do
      await_load(%{pid: pid, monitor: monitor, tag: tag}, timeout)
    end
  end

  defp await_load(%{tag: tag, monitor: monitor} = task, timeout) do
    receive do
      {^tag, {:loaded, result}} ->
        release(task)
        result

      {:DOWN, ^monitor, :process, _pid, reason} ->
        {:error, load_failed(Exception.format_exit(reason))}
    after
      max(timeout, 0) ->
        stop(task)

        {:error,
         Error.new(:request_timeout, "the source did not load within the request timeout",
           details: %{timeout: timeout}
         )}
    end
  end

  # A resolver is the host's code, so a raise in it becomes an error
  # response. The stack goes to the log with the details of the error.
  defp load_in_task(fun) do
    fun.()
  rescue
    exception -> {:error, load_failed(Exception.format(:error, exception, __STACKTRACE__))}
  end

  defp load_failed(reason) do
    Error.new(:internal, "the source resolver failed", details: %{reason: reason})
  end

  # A request that spent its whole timeout before the render (fetching
  # the source, say) has timed out; it was not refused for want of a
  # slot.
  defp time_left(timeout) when timeout > 0 do
    :ok
  end

  defp time_left(timeout) do
    {:error, timed_out(:started, timeout)}
  end

  # The task runs `work` only once the caller watches it, so a task that
  # ends at once is seen to end with its own reason, not as one that was
  # never there. It ends without running `work` if the caller ends first.
  defp start_task(task_supervisor, work) do
    gate = make_ref()
    caller = self()
    gated = fn -> run_when_watched(caller, gate, work) end

    case Task.Supervisor.start_child(task_supervisor, gated) do
      {:ok, pid} ->
        monitor = Process.monitor(pid)
        send(pid, {gate, :watched})
        {:ok, pid, monitor}

      {:error, reason} ->
        {:error,
         Error.new(:internal, "could not start a render task",
           details: %{reason: inspect(reason)}
         )}
    end
  end

  defp run_when_watched(caller, gate, work) do
    caller_monitor = Process.monitor(caller)

    receive do
      {^gate, :watched} ->
        Process.demonitor(caller_monitor, [:flush])
        work.()

      {:DOWN, ^caller_monitor, :process, _pid, _reason} ->
        :ok
    end
  end

  defp running(renderer) do
    task_supervisor = task_supervisor(renderer)

    if is_nil(Process.whereis(task_supervisor)) do
      {:error,
       Error.new(
         :internal,
         "#{inspect(renderer)} is not running; start it with the :image_plug application " <>
           "or add {Image.Plug.Renderer, name: #{inspect(renderer)}} to your supervision tree",
         details: %{renderer: renderer}
       )}
    else
      {:ok, task_supervisor}
    end
  end

  # ---------- caller side ----------

  defp await(%{tag: tag, monitor: monitor} = task, timeout, phase) do
    receive do
      {^tag, :queued} ->
        await(task, timeout, :queued)

      {^tag, :started} ->
        await(task, timeout, :started)

      {^tag, {:ready, :stream, content_type, headers}} ->
        {:ok, {:stream, receive_stream(task)}, content_type, headers}

      {^tag, {:ready, body, content_type, headers}} ->
        # The task may still be running `:on_complete`; let it finish.
        release(task)
        {:ok, body, content_type, headers}

      {^tag, {:error, %Error{}} = error} ->
        stop(task)
        error

      {:DOWN, ^monitor, :process, _pid, reason} ->
        {:error, crashed(reason)}
    after
      remaining(task.deadline) ->
        stop(task)
        {:error, timed_out(phase, timeout)}
    end
  end

  defp receive_stream(task) do
    Stream.resource(
      fn -> :open end,
      fn
        :open -> receive_chunk(task)
        finished -> {:halt, finished}
      end,
      fn
        :done -> release(task)
        _unfinished -> stop(task)
      end
    )
  end

  # A client slower than the encoder always has a chunk waiting, so the time
  # is looked at before the messages. Only the end of a body that has been
  # sent in full is still taken after it.
  defp receive_chunk(%{tag: tag} = task) do
    if remaining(task.deadline) > 0 do
      await_chunk(task)
    else
      receive do
        {^tag, :done} -> {:halt, :done}
      after
        0 -> out_of_time()
      end
    end
  end

  # The chunk is acknowledged before it is handed on, so the task
  # produces the next one while this one is being sent.
  defp await_chunk(%{tag: tag, monitor: monitor, pid: pid} = task) do
    receive do
      {^tag, {:chunk, data}} ->
        send(pid, {tag, :ack})
        {[data], :open}

      {^tag, :done} ->
        {:halt, :done}

      {^tag, :out_of_time} ->
        out_of_time()

      {^tag, {:stream_error, message}} ->
        cut_short(:pipeline_failed, "the render failed while streaming: #{message}")

      {:DOWN, ^monitor, :process, _pid, reason} ->
        cut_short(:pipeline_failed, "the render task exited: #{inspect(reason)}")
    after
      remaining(task.deadline) -> out_of_time()
    end
  end

  @spec out_of_time() :: no_return()
  defp out_of_time do
    cut_short(:request_timeout, "the :request_timeout ran out while streaming")
  end

  # Ending the stream here would end the response as if it were whole.
  # `Stream.resource/3` stops the task when this raises.
  @spec cut_short(atom(), String.t()) :: no_return()
  defp cut_short(tag, reason) do
    exception = IncompleteResponseError.exception(tag: tag, reason: reason)
    Logger.warning(exception.message)
    raise exception
  end

  # Kills the task (a no-operation when it has already exited) and drops any
  # messages it left behind. A task blocked inside a libvips call dies
  # when the call returns, and only then does the limiter free its slot.
  defp stop(%{pid: pid, monitor: monitor, tag: tag}) do
    Process.demonitor(monitor, [:flush])
    Process.exit(pid, :kill)
    flush(tag)
  end

  # Stops watching a task that delivered in full, without killing it,
  # so that its `:on_complete` work can finish.
  defp release(%{monitor: monitor, tag: tag}) do
    Process.demonitor(monitor, [:flush])
    flush(tag)
  end

  defp flush(tag) do
    receive do
      {^tag, _message} -> flush(tag)
    after
      0 -> :ok
    end
  end

  defp remaining(deadline) do
    max(deadline - System.monotonic_time(:millisecond), 0)
  end

  defp timed_out(:queued, timeout) do
    Error.new(:overloaded, "no render slot became free within the request timeout",
      details: %{timeout: timeout}
    )
  end

  # Before the task reports that it is queued or started, the time ran
  # out without waiting for a slot.
  defp timed_out(_starting_or_started, timeout) do
    Error.new(:request_timeout, "the render did not finish within the request timeout",
      details: %{timeout: timeout}
    )
  end

  defp crashed(reason) do
    Error.new(:pipeline_failed, "the render task exited", details: %{reason: inspect(reason)})
  end

  # ---------- task side ----------

  defp work(caller, tag, deadline, limiter, fun, on_complete) do
    task = %{
      caller: caller,
      caller_monitor: Process.monitor(caller),
      tag: tag,
      deadline: deadline,
      on_complete: on_complete
    }

    if wait_for_slot(Limiter.acquire(limiter), task) == :ok do
      send(caller, {tag, :started})

      fun
      |> produce()
      |> deliver(task)
    end
  end

  defp wait_for_slot(:granted, _task) do
    :ok
  end

  defp wait_for_slot(:queued, %{caller: caller, caller_monitor: caller_monitor, tag: tag}) do
    send(caller, {tag, :queued})

    receive do
      {:image_plug_slot, _limiter} -> :ok
      {:DOWN, ^caller_monitor, :process, _pid, _reason} -> :caller_gone
    end
  end

  # The task body is the boundary between the request and libvips,
  # whose bindings raise on some failures; a raise here must become an
  # error response rather than a crashed task.
  defp produce(fun) do
    fun.()
  rescue
    exception -> {:error, raised(exception)}
  end

  # The caller is told that the body is ready with the first chunk, and so
  # sends its status line only then: an encode that fails or times out
  # before that can still be answered with an error.
  defp deliver({:ok, {:stream, stream}, content_type, headers}, task) do
    ready = {:ready, :stream, content_type, headers}

    case send_chunks(stream, ready, task) do
      {:done, kept} ->
        send(task.caller, {task.tag, :done})
        complete(task, Enum.reverse(kept), content_type, headers)

      :caller_gone ->
        :ok

      :out_of_time ->
        send(task.caller, {task.tag, :out_of_time})

      {:error, exception} ->
        # Whichever the caller is waiting for; it discards the other.
        send(task.caller, {task.tag, {:error, raised(exception)}})
        send(task.caller, {task.tag, {:stream_error, Exception.message(exception)}})
    end
  end

  defp deliver({:ok, {:bytes, bytes} = body, content_type, headers}, task) do
    send(task.caller, {task.tag, {:ready, body, content_type, headers}})
    complete(task, bytes, content_type, headers)
  end

  defp deliver({:ok, body, content_type, headers}, task) do
    send(task.caller, {task.tag, {:ready, body, content_type, headers}})
  end

  defp deliver({:error, %Error{}} = error, task) do
    send(task.caller, {task.tag, error})
  end

  # Enumerating the stream is where libvips does the encode work.
  # The chunks are kept only when `:on_complete` needs the whole body.
  defp send_chunks(stream, ready, task) do
    sent =
      Enum.reduce_while(stream, :nothing, fn chunk, sent ->
        send_chunk(chunk, announce(sent, ready, task), task)
      end)

    if sent == :nothing do
      {:error, RuntimeError.exception("the encoder produced no data")}
    else
      sent
    end
  rescue
    exception -> {:error, exception}
  end

  defp announce(:nothing, ready, task) do
    send(task.caller, {task.tag, ready})
    []
  end

  defp announce({:done, kept}, _ready, _task) do
    kept
  end

  # The caller may be held up by its client in the middle of a send, where it
  # cannot see that the time is up, so the task gives up its slot by itself.
  defp send_chunk(chunk, kept, %{caller: caller, caller_monitor: caller_monitor, tag: tag} = task) do
    send(caller, {tag, {:chunk, chunk}})

    receive do
      {^tag, :ack} -> {:cont, {:done, keep(chunk, kept, task)}}
      {:DOWN, ^caller_monitor, :process, _pid, _reason} -> {:halt, :caller_gone}
    after
      remaining(task.deadline) -> {:halt, :out_of_time}
    end
  end

  defp keep(_chunk, kept, %{on_complete: nil}) do
    kept
  end

  defp keep(chunk, kept, _task) do
    [chunk | kept]
  end

  defp complete(%{on_complete: nil}, _body, _content_type, _headers) do
    :ok
  end

  # `:on_complete` is host or cache code running after the response was
  # sent; a raise in it must not crash the task's caller-facing work.
  defp complete(%{on_complete: on_complete}, body, content_type, headers) do
    on_complete.(body, content_type, headers)
  rescue
    exception ->
      Logger.warning("image_plug: :on_complete failed: #{Exception.message(exception)}")
  end

  defp raised(exception) do
    Error.new(:pipeline_failed, "the render raised",
      details: %{reason: Exception.message(exception)}
    )
  end

  @doc false
  def task_supervisor(name) do
    Module.concat(name, Tasks)
  end

  @doc false
  def limiter(name) do
    Module.concat(name, Limiter)
  end
end
