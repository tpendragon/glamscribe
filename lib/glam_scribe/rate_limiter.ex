defmodule GlamScribe.RateLimiter do
  @moduledoc """
  Fixed-window request counters in a public ETS table, for cheap per-client
  limits (API requests per token and per IP, registrations per IP, leases
  per account).

  A key's hits are counted in windows of `window_ms` (`div(now, window)`);
  once a window's count passes `limit` the caller gets
  `{:error, retry_after_ms}`, the time until the window ends. A burst of up
  to twice the limit can straddle a window boundary, which is fine for
  abuse limits. Counting is a single `:ets.update_counter/4`, so no process
  is in the request path; the owning process only sweeps expired windows
  (every minute).

  `now` (milliseconds since the epoch) can be passed explicitly, so tests
  move the clock instead of sleeping.
  """
  use GenServer

  @table __MODULE__
  @sweep_ms 60_000

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "The limiter's clock: milliseconds since the epoch."
  def now_ms, do: System.system_time(:millisecond)

  @doc """
  Count a hit on `key`: `:ok` while the window's count is within `limit`,
  else `{:error, retry_after_ms}`.
  """
  def hit(key, limit, window_ms, now \\ now_ms()) do
    {slot, ends} = window(key, window_ms, now)
    count = :ets.update_counter(@table, slot, {2, 1}, {slot, 0, ends})
    if count <= limit, do: :ok, else: {:error, ends - now}
  end

  @doc """
  Like `hit/4` but doesn't count: `:ok` if another hit would be allowed.
  For limits that count only what succeeded (`hit/4` afterwards).
  """
  def check(key, limit, window_ms, now \\ now_ms()) do
    {slot, ends} = window(key, window_ms, now)

    case :ets.lookup(@table, slot) do
      [{_, n, _}] when n >= limit -> {:error, ends - now}
      _ -> :ok
    end
  end

  @doc "Whole seconds to wait (at least 1), for a `Retry-After` header."
  def retry_after_seconds(ms), do: max(div(ms + 999, 1000), 1)

  @doc "Forget every count (tests)."
  def reset, do: :ets.delete_all_objects(@table)

  @doc "Drop windows that ended before `now`."
  def sweep(now \\ now_ms()),
    do: :ets.select_delete(@table, [{{:_, :_, :"$1"}, [{:<, :"$1", now}], [true]}])

  defp window(key, window_ms, now) do
    n = div(now, window_ms)
    {{key, n}, (n + 1) * window_ms}
  end

  @impl true
  def init(nil) do
    :ets.new(@table, [
      :named_table,
      :public,
      :set,
      read_concurrency: true,
      write_concurrency: true
    ])

    schedule_sweep()
    {:ok, nil}
  end

  @impl true
  def handle_info(:sweep, state) do
    sweep()
    schedule_sweep()
    {:noreply, state}
  end

  defp schedule_sweep, do: Process.send_after(self(), :sweep, @sweep_ms)
end
