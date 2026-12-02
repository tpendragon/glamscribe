defmodule GlamScribe.Workers.RefreshManifest do
  @moduledoc """
  Re-fetches an item's source manifest (`GlamScribe.IIIF.ManifestStore.refresh/1`,
  a conditional GET) after an admin reprocesses the item.

  In the `:collections` queue, with the other Figgy traffic (one request at
  a time); unique per item while waiting.
  """
  use Oban.Worker,
    queue: :collections,
    max_attempts: 3,
    unique: [keys: [:item_id], period: :infinity, states: [:available, :scheduled, :retryable]]

  alias GlamScribe.IIIF.ManifestStore
  alias GlamScribe.Library.Item

  def enqueue(item_id), do: %{item_id: item_id} |> new() |> Oban.insert()

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"item_id" => id}}) do
    case GlamScribe.Repo.get(Item, id) do
      nil ->
        {:cancel, :item_not_found}

      item ->
        case ManifestStore.refresh(item) do
          {:ok, _} -> :ok
          {:error, {:http, 404}} -> {:cancel, :manifest_not_found}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(2)
end
