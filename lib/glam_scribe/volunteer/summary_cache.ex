defmodule GlamScribe.Volunteer.SummaryCache do
  @moduledoc """
  The contribute page's `GlamScribe.Volunteer.summary/1` (several aggregates
  over pages and contributions), computed at most once per `interval_ms/0`
  however many people are watching and however often submissions arrive.

  The value lives in an ETS table this process owns; it's computed by
  whichever caller first finds it stale, holding a lock row so concurrent
  callers get the previous value instead of running the same queries (only
  a cold cache, with nothing to return yet, computes without the lock). A
  lock left by a caller that died is taken over after 30 s.

  Config (`config :glam_scribe, GlamScribe.Volunteer.SummaryCache`):
  `:interval_ms` (default 10000; 0 disables caching), and
  `:demand_interval_ms` (default 10000) for the workers' demand poll
  (`GlamScribe.Volunteer.cached_demand/1`), cached here too.
  """
  use GenServer

  @table __MODULE__
  @lock_timeout_ms 30_000

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "How long a computed summary is served (ms); 0 means never cached."
  def interval_ms,
    do: Application.get_env(:glam_scribe, __MODULE__, []) |> Keyword.get(:interval_ms, 10_000)

  @doc "How long a computed demand (`Volunteer.cached_demand/1`) is served (ms); 0: never."
  def demand_interval_ms,
    do:
      Application.get_env(:glam_scribe, __MODULE__, [])
      |> Keyword.get(:demand_interval_ms, 10_000)

  @doc """
  The summary, at most `interval_ms` old. Options (tests): `:interval_ms`,
  `:now` (monotonic ms), `:key` (a separate cache entry), `:compute` (what
  to cache, default `Volunteer.summary/0`).
  """
  def get(opts \\ []) do
    interval = Keyword.get_lazy(opts, :interval_ms, &interval_ms/0)
    now = Keyword.get_lazy(opts, :now, fn -> System.monotonic_time(:millisecond) end)
    key = Keyword.get(opts, :key, :summary)
    compute = Keyword.get(opts, :compute, &GlamScribe.Volunteer.summary/0)

    cached =
      case :ets.lookup(@table, key) do
        [{_, value, at}] -> {value, at}
        [] -> nil
      end

    cond do
      interval == 0 -> compute.()
      fresh?(cached, now, interval) -> elem(cached, 0)
      take_lock(key, now) -> refresh(key, compute, now)
      # someone else is refreshing: the previous value will do
      cached -> elem(cached, 0)
      true -> compute.()
    end
  end

  defp fresh?({_, at}, now, interval), do: now - at < interval
  defp fresh?(nil, _now, _interval), do: false

  defp refresh(key, compute, now) do
    value = compute.()
    :ets.insert(@table, {key, value, now})
    value
  after
    :ets.delete(@table, {:lock, key})
  end

  defp take_lock(key, now) do
    lock = {:lock, key}

    :ets.insert_new(@table, {lock, nil, now}) or
      case :ets.lookup(@table, lock) do
        # left by a caller that died while computing
        [{_, _, at}] when now - at >= @lock_timeout_ms ->
          :ets.insert(@table, {lock, nil, now})

        _ ->
          false
      end
  end

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, nil}
  end
end
