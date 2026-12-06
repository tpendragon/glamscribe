defmodule GlamScribe.Repo.Migrations.AddItemsManifestUrlIndex do
  @moduledoc """
  `GET /api/v1/lookup?manifest=` (and manifest requests) find items by their
  source manifest URL; without an index each lookup scans `items`.
  """
  use Ecto.Migration

  def change do
    create index(:items, [:manifest_url])
  end
end
