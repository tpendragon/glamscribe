defmodule GlamScribe.Search.Slots do
  @moduledoc """
  A cap on searches running at once, across every address (the per-address
  limit is `GlamScribeWeb.Plugs.RateLimit`, `:search`), so searches can't
  take the whole database pool or the machine's memory. `run/1` runs a
  function in a free slot or answers `:busy` straight away; a slot is freed
  when the function returns or its process dies. Slots: `:search_slots`
  (default 4, under the pool's 10 connections).
  """
  use GenServer

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "`{:ok, fun.()}`, or `:busy` when every slot is taken."
  def run(fun) do
    case GenServer.call(__MODULE__, {:acquire, self()}) do
      :ok ->
        try do
          {:ok, fun.()}
        after
          GenServer.call(__MODULE__, {:release, self()})
        end

      :busy ->
        :busy
    end
  end

  defp max, do: Application.get_env(:glam_scribe, :search_slots, 4)

  @impl true
  def init(nil), do: {:ok, %{}}

  @impl true
  def handle_call({:acquire, pid}, _from, held) do
    if map_size(held) >= max() or Map.has_key?(held, pid),
      do: {:reply, :busy, held},
      else: {:reply, :ok, Map.put(held, pid, Process.monitor(pid))}
  end

  def handle_call({:release, pid}, _from, held) do
    {ref, held} = Map.pop(held, pid)
    if ref, do: Process.demonitor(ref, [:flush])
    {:reply, :ok, held}
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _reason}, held),
    do: {:noreply, Map.delete(held, pid)}
end
