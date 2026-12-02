defmodule GlamScribeWeb.DownloadLimiter do
  @moduledoc """
  Caps concurrent bulk downloads (collection exports), per client IP
  (`GlamScribeWeb.ClientIP`) and in total, so one client can't tie up
  hundreds of connections and file handles with slow reads.

  A slot belongs to the process that acquired it and is released when that
  process says so or exits (it is monitored), so a request killed by its
  send deadline (`GlamScribeWeb.FileResponse`) can't leak a slot.

  Config (`config :glam_scribe, GlamScribeWeb.DownloadLimiter`): `:per_ip`
  (default 2), `:total` (default 32).
  """
  use GenServer

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  defp limits do
    cfg = Application.get_env(:glam_scribe, __MODULE__, [])
    {Keyword.get(cfg, :per_ip, 2), Keyword.get(cfg, :total, 32)}
  end

  @doc """
  Take a slot for `ip` on behalf of `pid` (default the caller):
  `{:ok, ref}`, or `{:error, :per_ip}` / `{:error, :total}` when full.
  """
  def acquire(ip, pid \\ self()), do: GenServer.call(__MODULE__, {:acquire, ip, pid})

  def release(ref), do: GenServer.call(__MODULE__, {:release, ref})

  @doc "Run `fun` holding a slot: `{:ok, fun_result}` or `{:error, reason}`."
  def with_slot(ip, fun) do
    case acquire(ip) do
      {:ok, ref} ->
        try do
          {:ok, fun.()}
        after
          release(ref)
        end

      error ->
        error
    end
  end

  # test helper: slots in use, `%{total: n, by_ip: %{ip => n}}`
  @doc false
  def usage, do: GenServer.call(__MODULE__, :usage)

  @impl true
  def init(nil), do: {:ok, %{holders: %{}, by_ip: %{}}}

  @impl true
  def handle_call({:acquire, ip, pid}, _from, state) do
    {per_ip, total} = limits()

    cond do
      map_size(state.holders) >= total ->
        {:reply, {:error, :total}, state}

      Map.get(state.by_ip, ip, 0) >= per_ip ->
        {:reply, {:error, :per_ip}, state}

      true ->
        ref = Process.monitor(pid)

        state = %{
          holders: Map.put(state.holders, ref, ip),
          by_ip: Map.update(state.by_ip, ip, 1, &(&1 + 1))
        }

        {:reply, {:ok, ref}, state}
    end
  end

  def handle_call({:release, ref}, _from, state) do
    Process.demonitor(ref, [:flush])
    {:reply, :ok, drop(state, ref)}
  end

  def handle_call(:usage, _from, state),
    do: {:reply, %{total: map_size(state.holders), by_ip: state.by_ip}, state}

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state), do: {:noreply, drop(state, ref)}

  defp drop(state, ref) do
    case Map.pop(state.holders, ref) do
      {nil, _} ->
        state

      {ip, holders} ->
        by_ip =
          case Map.fetch!(state.by_ip, ip) do
            1 -> Map.delete(state.by_ip, ip)
            n -> Map.put(state.by_ip, ip, n - 1)
          end

        %{holders: holders, by_ip: by_ip}
    end
  end
end
