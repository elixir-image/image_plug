defmodule Image.Plug.Renderer.LimiterTest do
  use ExUnit.Case, async: true
  doctest Image.Plug.Renderer.Limiter

  alias Image.Plug.Renderer.Limiter

  # Starts a process that asks for a slot, reports the answer, and then
  # stays alive until told to stop or killed.
  defp holder(limiter) do
    test = self()

    pid =
      spawn(fn ->
        send(test, {:answer, self(), Limiter.acquire(limiter)})

        receive do
          :stop -> :ok
        end
      end)

    assert_receive {:answer, ^pid, answer}
    {pid, answer}
  end

  setup do
    limiter = start_supervised!({Limiter, max_concurrency: 2})
    %{limiter: limiter}
  end

  test "grants slots up to the limit and queues the rest", %{limiter: limiter} do
    {_a, :granted} = holder(limiter)
    {_b, :granted} = holder(limiter)
    {_c, :queued} = holder(limiter)

    assert Limiter.stats(limiter) == %{active: 2, queued: 1, max_concurrency: 2}
  end

  test "hands a freed slot to the oldest waiter", %{limiter: limiter} do
    {a, :granted} = holder(limiter)
    {_b, :granted} = holder(limiter)

    test = self()

    waiter = fn label ->
      spawn(fn ->
        :queued = Limiter.acquire(limiter)
        send(test, {:queued, label})

        receive do
          {:image_plug_slot, _limiter} -> send(test, {:granted, label})
        end

        receive do
          :stop -> :ok
        end
      end)
    end

    waiter.(:first)
    assert_receive {:queued, :first}
    waiter.(:second)
    assert_receive {:queued, :second}

    send(a, :stop)

    assert_receive {:granted, :first}
    refute_receive {:granted, :second}, 50
    assert %{active: 2, queued: 1} = Limiter.stats(limiter)
  end

  test "releases the slot of a holder that is killed", %{limiter: limiter} do
    {a, :granted} = holder(limiter)
    {_b, :granted} = holder(limiter)

    Process.exit(a, :kill)

    # The limiter learns of the exit from a monitor message, which may
    # arrive after a new request, so wait for it to free the slot.
    eventually_active(limiter, 1)
    assert {_c, :granted} = holder(limiter)
  end

  defp eventually_active(limiter, count, attempts \\ 50) do
    case Limiter.stats(limiter) do
      %{active: ^count} ->
        :ok

      stats when attempts == 0 ->
        flunk("expected #{count} active slots, got #{inspect(stats)}")

      _stats ->
        Process.sleep(5)
        eventually_active(limiter, count, attempts - 1)
    end
  end

  test "skips a waiter that exited before its turn", %{limiter: limiter} do
    {a, :granted} = holder(limiter)
    {_b, :granted} = holder(limiter)
    {gone, :queued} = holder(limiter)

    Process.exit(gone, :kill)
    send(a, :stop)

    # The freed slot is not given to the dead waiter, so it is free.
    Process.sleep(20)
    assert %{active: 1, queued: 0} = Limiter.stats(limiter)
    assert {_c, :granted} = holder(limiter)
  end
end
