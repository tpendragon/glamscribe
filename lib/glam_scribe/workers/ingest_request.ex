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
  """
  use Oban.Worker,
    queue: :requests,
    max_attempts: 3,
    unique: [keys: [:request_id], states: [:available, :scheduled, :retryable, :executing]]

  alias GlamScribe.ManifestRequests
  alias GlamScribe.Library.ManifestRequest

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"request_id" => id}}) do
    case GlamScribe.Repo.get(ManifestRequest, id) do
      nil ->
        {:cancel, :request_not_found}

      req ->
        case ManifestRequests.ingest(req) do
          {:ok, _} -> :ok
          {:error, :not_approved} -> {:cancel, :institution_not_approved}
        end
    end
  end

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(5)
end
