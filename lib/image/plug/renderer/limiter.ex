defmodule Image.Plug.Renderer.Limiter do
  @moduledoc """
  Caps how many renders run at once.

  A process asks for a slot with `acquire/1`. When fewer than
  `:max_concurrency` slots are held, the slot is granted at once;
  otherwise the process joins a first-in, first-out queue and is sent
  `{:image_plug_slot, limiter_pid}` when a slot frees. The limiter
  monitors every holder and every waiter, so a slot is released, and a
  waiter dropped, when that process exits for any reason. There is no
  explicit release: a render holds its slot for as long as its task
  lives.

  The limiter is started by `Image.Plug.Renderer`; hosts do not start
  it directly.

  """

  use GenServer

  @typedoc "Options accepted by `start_link/1`."
  @type option :: {:name, GenServer.name()} | {:max_concurrency, pos_integer()}

  @doc false
  @spec start_link([option()]) :: GenServer.on_start()
  def start_link(options) do
    {name, options} = Keyword.pop(options, :name)
    GenServer.start_link(__MODULE__, options, name: name)
  end

  @doc """
  Asks for a render slot on behalf of the calling process.

  ### Arguments

  * `limiter` is the limiter's name or pid.

  ### Returns

  * `:granted` when a slot is held by the caller from now until it
    exits, or

  * `:queued` when the caller is waiting. It will be sent
    `{:image_plug_slot, limiter_pid}` when its slot is granted.

  ### Examples

      iex> {:ok, limiter} = Image.Plug.Renderer.Limiter.start_link(max_concurrency: 1)
      iex> Image.Plug.Renderer.Limiter.acquire(limiter)
      :granted

  """
  @spec acquire(GenServer.server()) :: :granted | :queued
  def acquire(limiter) do
    GenServer.call(limiter, :acquire)
  end

  @doc """
  Returns the number of slots held and the number of processes
  waiting.

  ### Arguments

  * `limiter` is the limiter's name or pid.

  ### Returns

  * `%{active: non_neg_integer(), queued: non_neg_integer(), max_concurrency: pos_integer()}`.

  ### Examples

      iex> {:ok, limiter} = Image.Plug.Renderer.Limiter.start_link(max_concurrency: 2)
      iex> Image.Plug.Renderer.Limiter.stats(limiter)
      %{active: 0, queued: 0, max_concurrency: 2}

  """
  @spec stats(GenServer.server()) :: %{
          active: non_neg_integer(),
          queued: non_neg_integer(),
          max_concurrency: pos_integer()
        }
  def stats(limiter) do
    GenServer.call(limiter, :stats)
  end

  @impl GenServer
  def init(options) do
    max_concurrency = Keyword.fetch!(options, :max_concurrency)
    {:ok, %{max_concurrency: max_concurrency, active: %{}, queue: :queue.new(), waiting: %{}}}
  end

  @impl GenServer
  def handle_call(:acquire, {pid, _tag}, state) do
    monitor = Process.monitor(pid)

    if map_size(state.active) < state.max_concurrency do
      {:reply, :granted, %{state | active: Map.put(state.active, monitor, pid)}}
    else
      state = %{
        state
        | queue: :queue.in(monitor, state.queue),
          waiting: Map.put(state.waiting, monitor, pid)
      }

      {:reply, :queued, state}
    end
  end

  def handle_call(:stats, _from, state) do
    stats = %{
      active: map_size(state.active),
      queued: map_size(state.waiting),
      max_concurrency: state.max_concurrency
    }

    {:reply, stats, state}
  end

  @impl GenServer
  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    cond do
      Map.has_key?(state.active, monitor) ->
        state = %{state | active: Map.delete(state.active, monitor)}
        {:noreply, grant_next(state)}

      Map.has_key?(state.waiting, monitor) ->
        {:noreply, %{state | waiting: Map.delete(state.waiting, monitor)}}

      true ->
        {:noreply, state}
    end
  end

  # Grants the freed slot to the oldest waiter still alive. A waiter
  # that exited is no longer in `:waiting`, so its stale queue entry is
  # skipped.
  defp grant_next(state) do
    case :queue.out(state.queue) do
      {:empty, _queue} ->
        state

      {{:value, monitor}, queue} ->
        state = %{state | queue: queue}
        promote(Map.fetch(state.waiting, monitor), monitor, state)
    end
  end

  defp promote({:ok, pid}, monitor, state) do
    send(pid, {:image_plug_slot, self()})

    %{
      state
      | waiting: Map.delete(state.waiting, monitor),
        active: Map.put(state.active, monitor, pid)
    }
  end

  defp promote(:error, _monitor, state) do
    grant_next(state)
  end
end
