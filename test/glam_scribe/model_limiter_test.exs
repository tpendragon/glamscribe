defmodule GlamScribe.ModelLimiterTest do
  use ExUnit.Case, async: true

  alias GlamScribe.ModelLimiter

  setup do
    %{lim: start_supervised!({ModelLimiter, name: :"lim_#{System.unique_integer([:positive])}"})}
  end

  # start a call that holds its slot until told to finish
  defp hold(lim, key, max) do
    test = self()

    pid =
      spawn(fn ->
        ModelLimiter.run(lim, key, max, fn ->
          send(test, {:running, self()})
          receive do: (:finish -> :ok)
        end)

        send(test, {:finished, self()})
      end)

    pid
  end

  # wait until `n` callers are queued for `key` (spawned callers race the test)
  defp await_waiting(lim, key, n, tries \\ 200) do
    q = :sys.get_state(lim).waiting |> Map.get(key, :queue.new())

    cond do
      :queue.len(q) == n -> :ok
      tries == 0 -> flunk("expected #{n} waiting for #{key}")
      true -> await_waiting(lim, key, n, tries - 1)
    end
  end

  test "at most `max` calls per key run at once; waiters go in order", %{lim: lim} do
    a = hold(lim, "nemo", 1)
    assert_receive {:running, ^a}

    b = hold(lim, "nemo", 1)
    await_waiting(lim, "nemo", 1)
    c = hold(lim, "nemo", 1)
    await_waiting(lim, "nemo", 2)
    refute_received {:running, _}

    # other keys aren't affected
    other = hold(lim, "ovis", 1)
    assert_receive {:running, ^other}

    send(a, :finish)
    assert_receive {:running, ^b}
    refute_received {:running, ^c}
    send(b, :finish)
    assert_receive {:running, ^c}
    send(c, :finish)
    assert_receive {:finished, ^c}
  end

  test "returns the function's value and frees the slot when it raises", %{lim: lim} do
    assert ModelLimiter.run(lim, "k", 1, fn -> :value end) == :value
    assert_raise RuntimeError, fn -> ModelLimiter.run(lim, "k", 1, fn -> raise "boom" end) end
    assert ModelLimiter.run(lim, "k", 1, fn -> :again end) == :again
  end

  test "a caller that dies frees its slot", %{lim: lim} do
    a = hold(lim, "k", 1)
    assert_receive {:running, ^a}
    b = hold(lim, "k", 1)
    await_waiting(lim, "k", 1)

    ref = Process.monitor(a)
    Process.exit(a, :kill)
    assert_receive {:DOWN, ^ref, :process, ^a, :killed}
    assert_receive {:running, ^b}
  end

  test "when a running caller dies, later waiters stay queued in order", %{lim: lim} do
    a = hold(lim, "k", 1)
    assert_receive {:running, ^a}
    b = hold(lim, "k", 1)
    await_waiting(lim, "k", 1)
    c = hold(lim, "k", 1)
    await_waiting(lim, "k", 2)

    ref = Process.monitor(a)
    Process.exit(a, :kill)
    assert_receive {:DOWN, ^ref, :process, ^a, :killed}
    assert_receive {:running, ^b}
    refute_received {:running, ^c}
    await_waiting(lim, "k", 1)

    send(b, :finish)
    assert_receive {:running, ^c}
    send(c, :finish)
    assert_receive {:finished, ^c}
  end

  test "a release from a caller holding no slot is ignored", %{lim: lim} do
    GenServer.cast(lim, {:release, "k", self()})
    assert %{running: running} = :sys.get_state(lim)
    assert running == %{}
  end

  test "max above 1 allows that many", %{lim: lim} do
    a = hold(lim, "k", 2)
    b = hold(lim, "k", 2)
    assert_receive {:running, ^a}
    assert_receive {:running, ^b}
    c = hold(lim, "k", 2)
    await_waiting(lim, "k", 1)
    refute_received {:running, ^c}
  end

  test "without a running limiter, calls just run" do
    assert ModelLimiter.run(:no_such_limiter, "k", 1, fn -> :ran end) == :ran
  end
end
