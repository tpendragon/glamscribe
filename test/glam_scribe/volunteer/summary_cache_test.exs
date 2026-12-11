defmodule GlamScribe.Volunteer.SummaryCacheTest do
  # each test has its own cache entry (`key:`) and clock (`now:`)
  use ExUnit.Case, async: true

  alias GlamScribe.Volunteer.SummaryCache

  @table GlamScribe.Volunteer.SummaryCache

  setup do
    key = {:test, make_ref()}
    test = self()
    n = :counters.new(1, [])

    compute = fn ->
      :counters.add(n, 1, 1)
      send(test, :computed)
      %{computed: :counters.get(n, 1)}
    end

    %{key: key, compute: compute, get: &SummaryCache.get([key: key, compute: compute] ++ &1)}
  end

  test "computes once per interval however often it's asked", %{get: get} do
    for t <- [0, 10, 2_999] do
      assert get.(interval_ms: 3_000, now: t) == %{computed: 1}
    end

    assert get.(interval_ms: 3_000, now: 3_000) == %{computed: 2}
    assert get.(interval_ms: 3_000, now: 3_500) == %{computed: 2}
  end

  test "an interval of 0 never caches", %{get: get} do
    assert get.(interval_ms: 0, now: 0) == %{computed: 1}
    assert get.(interval_ms: 0, now: 0) == %{computed: 2}
  end

  test "while someone else refreshes, the previous value is served", %{key: key, get: get} do
    assert get.(interval_ms: 1_000, now: 0) == %{computed: 1}
    assert_received :computed
    :ets.insert(@table, {{:lock, key}, nil, 1_500})

    assert get.(interval_ms: 1_000, now: 2_000) == %{computed: 1}
    refute_received :computed
  end

  test "with nothing cached yet, a locked refresh doesn't make callers wait", %{
    key: key,
    get: get
  } do
    :ets.insert(@table, {{:lock, key}, nil, 0})
    assert get.(interval_ms: 1_000, now: 10) == %{computed: 1}
    # and it isn't stored: the refresher in progress will store its own
    assert :ets.lookup(@table, key) == []
  end

  test "a lock left by a refresher that died is taken over", %{key: key, get: get} do
    :ets.insert(@table, {{:lock, key}, nil, 0})
    assert get.(interval_ms: 1_000, now: 30_000) == %{computed: 1}
    assert [{_, %{computed: 1}, 30_000}] = :ets.lookup(@table, key)
    assert :ets.lookup(@table, {:lock, key}) == []
  end

  test "a failed refresh releases the lock", %{key: key} do
    assert_raise RuntimeError, fn ->
      SummaryCache.get(key: key, interval_ms: 1_000, now: 0, compute: fn -> raise "db down" end)
    end

    assert :ets.lookup(@table, {:lock, key}) == []
  end

  test "tests run with caching off (config); production caches for 10 s" do
    assert SummaryCache.interval_ms() == 0
  end
end
