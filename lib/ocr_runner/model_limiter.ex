defmodule OcrRunner.ModelLimiter do
  @moduledoc """
  Per-node cap on concurrent requests to one model server.

  Some model servers fail under concurrent requests (mlx-vlm serving Nemotron
  Parse answers 500 "Only length-1 arrays can be converted to Python scalars"
  when two pages arrive at once). A model spec's `concurrency:` is enforced
  here across every caller on the node (all pages in the Oban queue, all
  regions), not just within one page.

      ModelLimiter.run("nemotron-page", 1, fn -> request() end)

  Callers wait in FIFO order. A slot is freed when the function returns or
  raises, or when the caller dies (monitored).
  """
  use GenServer

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, :ok, Keyword.put_new(opts, :name, __MODULE__))

  @doc "Run `fun` once fewer than `max` calls for `key` are running."
  def run(server \\ __MODULE__, key, max, fun) when is_integer(max) and max > 0 do
    # not started (e.g. a script without the app): no limit
    if GenServer.whereis(server) do
      :ok = GenServer.call(server, {:acquire, key, max}, :infinity)

      try do
        fun.()
      after
        GenServer.cast(server, {:release, key, self()})
      end
    else
      fun.()
    end
  end

  @impl true
  def init(:ok), do: {:ok, %{running: %{}, waiting: %{}}}

  @impl true
  def handle_call({:acquire, key, max}, {pid, _} = from, s) do
    running = Map.get(s.running, key, [])

    if length(running) < max do
      {:reply, :ok, grant(s, key, pid)}
    else
      q = Map.get(s.waiting, key, :queue.new())
      {:noreply, put_in(s.waiting[key], :queue.in({from, max}, q))}
    end
  end

  @impl true
  def handle_cast({:release, key, pid}, s), do: {:noreply, release(s, key, pid)}

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _}, s) do
    s =
      Enum.reduce(s.running, s, fn {key, pids}, acc ->
        if Enum.any?(pids, fn {p, _} -> p == pid end), do: release(acc, key, pid), else: acc
      end)

    # drop it from any wait queue too
    waiting =
      Map.new(s.waiting, fn {k, q} ->
        {k, :queue.filter(fn {{p, _}, _} -> p != pid end, q)}
      end)

    {:noreply, %{s | waiting: waiting}}
  end

  defp grant(s, key, pid) do
    ref = Process.monitor(pid)
    update_in(s.running[key], &[{pid, ref} | &1 || []])
  end

  defp release(s, key, pid) do
    {mine, rest} = Enum.split_with(Map.get(s.running, key, []), fn {p, _} -> p == pid end)

    case mine do
      [{_, ref} | others] ->
        Process.demonitor(ref, [:flush])
        s = put_in(s.running[key], others ++ rest)
        next(s, key)

      [] ->
        s
    end
  end

  # hand freed slots to waiters, in order
  defp next(s, key) do
    q = Map.get(s.waiting, key, :queue.new())

    case :queue.out(q) do
      {{:value, {{pid, _} = from, max}}, q} ->
        if length(Map.get(s.running, key, [])) < max do
          GenServer.reply(from, :ok)
          s |> put_in([:waiting, key], q) |> grant(key, pid) |> next(key)
        else
          s
        end

      {:empty, _} ->
        s
    end
  end
end
