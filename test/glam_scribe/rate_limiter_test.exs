defmodule GlamScribe.RateLimiterTest do
  # every test uses its own keys; time is passed in, never slept
  use ExUnit.Case, async: true

  alias GlamScribe.RateLimiter

  defp key, do: {:test, make_ref()}

  test "allows up to the limit per window, then says how long to wait" do
    k = key()
    t = 1_200_000_000_000

    assert RateLimiter.hit(k, 2, 60_000, t) == :ok
    assert RateLimiter.hit(k, 2, 60_000, t + 1) == :ok
    # the window [t, t + 60s) ends 59 999 ms after t + 1
    assert RateLimiter.hit(k, 2, 60_000, t + 1) == {:error, 59_999}

    # the next window starts afresh
    assert RateLimiter.hit(k, 2, 60_000, t + 60_000) == :ok
  end

  test "check/4 asks without counting" do
    k = key()
    t = 2_000_000_000_000

    assert RateLimiter.check(k, 1, 1_000, t) == :ok
    assert RateLimiter.check(k, 1, 1_000, t) == :ok
    assert RateLimiter.hit(k, 1, 1_000, t) == :ok
    assert RateLimiter.check(k, 1, 1_000, t + 400) == {:error, 600}
    assert RateLimiter.check(k, 1, 1_000, t + 1_000) == :ok
  end

  test "keys are counted separately" do
    t = 3_000_000_000_000
    [a, b] = [key(), key()]
    assert RateLimiter.hit(a, 1, 1_000, t) == :ok
    assert {:error, _} = RateLimiter.hit(a, 1, 1_000, t)
    assert RateLimiter.hit(b, 1, 1_000, t) == :ok
  end

  test "Retry-After is whole seconds, at least one" do
    assert RateLimiter.retry_after_seconds(1) == 1
    assert RateLimiter.retry_after_seconds(1_000) == 1
    assert RateLimiter.retry_after_seconds(1_001) == 2
    assert RateLimiter.retry_after_seconds(0) == 1
  end

  test "sweeping drops windows that have ended, and the owner sweeps on its own" do
    k = key()
    # a window long gone
    assert RateLimiter.hit(k, 1, 1_000, 5_000) == :ok
    assert {:error, _} = RateLimiter.hit(k, 1, 1_000, 5_000)

    pid = Process.whereis(RateLimiter)
    send(pid, :sweep)
    _ = :sys.get_state(pid)

    # forgotten: the old window counts from zero again
    assert RateLimiter.hit(k, 1, 1_000, 5_000) == :ok
    assert RateLimiter.sweep(RateLimiter.now_ms()) >= 1
  end
end
