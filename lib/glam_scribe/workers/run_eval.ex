defmodule GlamScribe.Workers.RunEval do
  @moduledoc "Runs one eval (pipeline over the eval set) on the :evals queue."
  # retries cover transient failures (model server restarts, dev code reloads)
  use Oban.Worker, queue: :evals, max_attempts: 3

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    opts =
      [notes: args["notes"], layout: Map.get(args, "layout", true)]
      |> then(fn o -> if c = args["categories"], do: [{:categories, c} | o], else: o end)

    {:ok, _run, _results} = GlamScribe.Evals.run(args["pipeline"], opts)
    :ok
  end

  @impl Oban.Worker
  def timeout(_job), do: :timer.hours(6)

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}), do: 30 * attempt
end
