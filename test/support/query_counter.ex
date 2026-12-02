defmodule GlamScribe.QueryCounter do
  @moduledoc """
  Counts the Ecto queries a function runs — in the test process and in any
  process it spawned (LiveViews, tasks: anything with the test pid in
  `$callers`), so concurrent tests don't interfere.

      {result, queries} = QueryCounter.count(fn -> Browse.list(filters) end)
      assert length(queries) == 1
  """

  @event [:glam_scribe, :repo, :query]

  def count(fun) do
    ref = make_ref()
    id = {__MODULE__, ref}
    :telemetry.attach(id, @event, &__MODULE__.handle_event/4, %{test: self(), ref: ref})

    try do
      result = fun.()
      {result, drain(ref, [])}
    after
      :telemetry.detach(id)
    end
  end

  @doc false
  def handle_event(_event, _measurements, meta, %{test: test, ref: ref}) do
    callers = Process.get(:"$callers") || []

    if self() == test or test in callers do
      send(test, {ref, meta.query})
    end
  end

  defp drain(ref, acc) do
    receive do
      {^ref, sql} -> drain(ref, [sql | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
