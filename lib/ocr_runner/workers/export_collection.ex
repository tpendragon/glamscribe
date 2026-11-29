defmodule OcrRunner.Workers.ExportCollection do
  @moduledoc """
  (Re)generates a collection's bulk download files
  (`OcrRunner.CollectionExports.generate/1`).

  Runs in the light `:exports` queue, which the node serving HTTP runs (the
  files are served from its disk). Unique per collection among waiting
  jobs: changes while a job waits join it (the debounce), a change while
  one is executing schedules the next.
  """
  use Oban.Worker,
    queue: :exports,
    max_attempts: 5,
    unique: [
      keys: [:collection_id],
      period: :infinity,
      states: [:available, :scheduled, :retryable]
    ]

  alias OcrRunner.CollectionExports
  alias OcrRunner.Library.Collection

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"collection_id" => id}}) do
    case OcrRunner.Repo.get(Collection, id) do
      nil ->
        {:cancel, :collection_not_found}

      collection ->
        {_written_or_unchanged, _export} = CollectionExports.generate(collection)
        :ok
    end
  end

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(30)
end
