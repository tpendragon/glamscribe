defmodule GlamScribe.Workers.IngestRequest do
  @moduledoc """
  Ingests one public manifest request (`GlamScribe.ManifestRequests.ingest/1`)
  once its institution is approved: one HTTP fetch (plus same-domain
  redirects), then the item is created like an admin ingest.

  Runs in the light `:requests` queue (concurrency 1), apart from
  `:collections`, whose jobs can talk to Figgy for hours. A request whose
  institution isn't approved (any more) is cancelled without fetching; one
  that isn't pending is done. Unique per request among unfinished jobs, so
  approving twice doesn't fetch twice.

  A library that's busy or asking us to slow down (403, 429, 5xx, a
  timeout; `GlamScribe.ManifestRequests.busy?/1`) is asked again after 5,
  10, 20, 40 and 80 minutes; the request fails only after the last try.
  """
  use Oban.Worker,
    queue: :requests,
    max_attempts: 6,
    unique: [keys: [:request_id], states: [:available, :scheduled, :retryable, :executing]]

  alias GlamScribe.ManifestRequests
  alias GlamScribe.Library.ManifestRequest

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"request_id" => id}} = job) do
    case GlamScribe.Repo.get(ManifestRequest, id) do
      nil ->
        {:cancel, :request_not_found}

      req ->
        case ManifestRequests.ingest(req, final: job.attempt >= job.max_attempts) do
          {:ok, _} -> :ok
          {:error, :not_approved} -> {:cancel, :institution_not_approved}
          # Oban tries again after backoff/1
          {:error, {:busy, reason}} -> {:error, {:busy, reason}}
        end
    end
  end

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(5)

  # 5, 10, 20, 40, 80 minutes: long enough for a library's rate limit to reset
  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}), do: 300 * Integer.pow(2, attempt - 1)
end
