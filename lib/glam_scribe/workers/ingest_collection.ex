defmodule GlamScribe.Workers.IngestCollection do
  @moduledoc """
  Ingests a digital-collections collection, a chunk of search pages per job
  (`GlamScribe.Collections.run/2`).

  Runs in the dedicated `:collections` queue (concurrency 1), so at most one
  collection talks to Figgy at a time, one manifest after another. A job
  that has more pages left inserts a continuation job instead of running
  for hours (Oban's Lifeline would mistake a very long job for an orphan).
  Progress lives on the collection row, so retries and continuations resume
  from its `next_page`.

  Unique per collection among waiting jobs: queueing a collection twice
  doesn't stack jobs, but a continuation can be inserted while its
  predecessor is still executing.
  """
  use Oban.Worker,
    queue: :collections,
    max_attempts: 10,
    unique: [keys: [:collection_id], states: [:available, :scheduled, :retryable]]

  alias GlamScribe.Collections
  alias GlamScribe.Library.Collection

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"collection_id" => id} = args}) do
    case GlamScribe.Repo.get(Collection, id) do
      nil ->
        {:cancel, :collection_not_found}

      collection ->
        opts = if args["max_pages"], do: [max_pages: args["max_pages"]], else: []

        case Collections.run(collection, opts) do
          {:done, _} ->
            :ok

          {:more, _} ->
            args |> new() |> Oban.insert!()
            :ok

          {:error, _reason, failed} ->
            {:error, failed.error}
        end
    end
  end

  @impl Oban.Worker
  def timeout(_job), do: :timer.hours(2)
end
