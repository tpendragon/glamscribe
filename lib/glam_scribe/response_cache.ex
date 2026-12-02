defmodule GlamScribe.ResponseCache do
  @moduledoc """
  A small, bounded in-memory cache of generated response bodies (the forked
  IIIF manifest, an item's annotation collection), so a popular item isn't
  rebuilt from its pages and source manifest on every request.

  Entries are keyed by `{kind, item_id}` and carry a `version` (the item's
  data freshness, the source manifest's SHA-256): a lookup with a different
  version is a miss and replaces the entry, so stale bodies never pile up
  and are never served.

  Bounded by `:max_entries` (default 500) and `:max_bytes` (default 64 MB)
  (`config :glam_scribe, GlamScribe.ResponseCache`); past either, the least
  recently used entries are dropped. Bodies bigger than a quarter of
  `:max_bytes` are not cached.

  Reads and writes go straight to a public ETS table; the process owns it
  and trims it.
  """
  use GenServer

  @table __MODULE__

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  defp limits do
    cfg = Application.get_env(:glam_scribe, __MODULE__, [])
    {Keyword.get(cfg, :max_entries, 500), Keyword.get(cfg, :max_bytes, 64 * 1024 * 1024)}
  end

  @doc """
  The cached binary for `key` at `version`, or `fun.()`'s. `fun` returns
  `{:cache, binary}` (stored) or `{:nocache, binary}` (returned only: e.g.
  built from a fallback that a later request should retry).
  """
  def fetch(key, version, fun) do
    case :ets.lookup(@table, key) do
      [{^key, ^version, body, _size, _used}] ->
        :ets.update_element(@table, key, {5, now()})
        body

      _ ->
        case fun.() do
          {:cache, body} when is_binary(body) ->
            put(key, version, body)
            body

          {:nocache, body} ->
            body
        end
    end
  end

  defp put(key, version, body) do
    {_, max_bytes} = limits()

    if byte_size(body) <= div(max_bytes, 4) do
      :ets.insert(@table, {key, version, body, byte_size(body), now()})
      GenServer.cast(__MODULE__, :trim)
    end
  end

  @doc """
  Whether data last modified at `last_modified` may be cached under a
  version made from it. Timestamps have whole-second precision, so a change
  in the same second as `last_modified` wouldn't change the version: only
  cache once that second has passed (check before reading the data). Any
  later change then carries a later timestamp and a new version.
  """
  def settled?(%NaiveDateTime{} = last_modified, now \\ NaiveDateTime.utc_now()) do
    NaiveDateTime.compare(
      NaiveDateTime.truncate(now, :second),
      NaiveDateTime.truncate(last_modified, :second)
    ) == :gt
  end

  # test helper: drops everything between tests
  @doc false
  def clear, do: :ets.delete_all_objects(@table)

  @doc "`%{entries:, bytes:}`."
  def stats do
    :ets.foldl(
      fn {_, _, _, size, _}, acc ->
        %{acc | entries: acc.entries + 1, bytes: acc.bytes + size}
      end,
      %{entries: 0, bytes: 0},
      @table
    )
  end

  @doc false
  # synchronous trim (tests)
  def trim, do: GenServer.call(__MODULE__, :trim)

  defp now, do: System.monotonic_time()

  @impl true
  def init(nil) do
    :ets.new(@table, [
      :named_table,
      :public,
      :set,
      read_concurrency: true,
      write_concurrency: true
    ])

    {:ok, nil}
  end

  @impl true
  def handle_cast(:trim, state) do
    do_trim()
    {:noreply, state}
  end

  @impl true
  def handle_call(:trim, _from, state) do
    do_trim()
    {:reply, :ok, state}
  end

  defp do_trim do
    {max_entries, max_bytes} = limits()
    %{entries: n, bytes: bytes} = stats()

    if n > max_entries or bytes > max_bytes do
      @table
      |> :ets.tab2list()
      |> Enum.sort_by(fn {_, _, _, _, used} -> used end)
      |> Enum.reduce_while({n, bytes}, fn {key, _, _, size, _}, {n, bytes} ->
        if n > max_entries or bytes > max_bytes do
          :ets.delete(@table, key)
          {:cont, {n - 1, bytes - size}}
        else
          {:halt, {n, bytes}}
        end
      end)
    end

    :ok
  end
end
