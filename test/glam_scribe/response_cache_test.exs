defmodule GlamScribe.ResponseCacheTest do
  # the cache is global: not async
  use ExUnit.Case, async: false

  import GlamScribe.TaskHelpers, only: [put_env: 2]

  alias GlamScribe.ResponseCache

  setup do
    ResponseCache.clear()
    :ok
  end

  test "hits at the same version; a new version replaces the entry" do
    assert ResponseCache.fetch({:m, "a"}, 1, fn -> {:cache, "one"} end) == "one"
    assert ResponseCache.fetch({:m, "a"}, 1, fn -> flunk("rebuilt") end) == "one"
    assert ResponseCache.fetch({:m, "a"}, 2, fn -> {:cache, "two"} end) == "two"
    assert ResponseCache.stats() == %{entries: 1, bytes: 3}
  end

  test ":nocache bodies are returned, not stored" do
    assert ResponseCache.fetch({:m, "b"}, 1, fn -> {:nocache, "x"} end) == "x"
    assert ResponseCache.stats().entries == 0
  end

  test "bounded by entries and bytes, dropping the least recently used" do
    put_env(ResponseCache, max_entries: 2, max_bytes: 100)

    ResponseCache.fetch(:a, 1, fn -> {:cache, "aaaa"} end)
    ResponseCache.fetch(:b, 1, fn -> {:cache, "bbbb"} end)
    # touch :a, so :b is the least recently used
    ResponseCache.fetch(:a, 1, fn -> flunk("rebuilt") end)
    ResponseCache.fetch(:c, 1, fn -> {:cache, "cccc"} end)
    ResponseCache.trim()

    assert ResponseCache.stats().entries == 2
    assert ResponseCache.fetch(:a, 1, fn -> flunk("evicted") end) == "aaaa"
    assert ResponseCache.fetch(:b, 1, fn -> {:nocache, "gone"} end) == "gone"

    # too big for the cache at all (over a quarter of max_bytes)
    ResponseCache.fetch(:big, 1, fn -> {:cache, String.duplicate("x", 26)} end)
    refute ResponseCache.stats().bytes > 8

    put_env(ResponseCache, max_entries: 10, max_bytes: 10)
    ResponseCache.trim()
    assert ResponseCache.stats().bytes <= 10
  end

  test "settled?/2: only once the last-modified second has passed" do
    lm = ~N[2026-11-29 10:00:00.700000]
    refute ResponseCache.settled?(lm, ~N[2026-11-29 10:00:00.900000])
    assert ResponseCache.settled?(lm, ~N[2026-11-29 10:00:01.000000])
    assert ResponseCache.settled?(~N[2020-01-01 00:00:00])
  end
end
