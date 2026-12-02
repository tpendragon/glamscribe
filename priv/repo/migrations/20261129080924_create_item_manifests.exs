defmodule GlamScribe.Repo.Migrations.CreateItemManifests do
  use Ecto.Migration

  # The source IIIF manifest of each item, as fetched from Figgy at ingest,
  # so public requests (the forked manifest) never go back to Figgy.
  #
  # Stored as the gzipped response body (bytea), not jsonb: nothing ever
  # queries inside a manifest, it is only loaded whole to build the fork,
  # so jsonb's parsed form buys nothing and costs a re-serialisation (and
  # reorders keys). Raw bytes keep the source exactly as served (its
  # SHA-256 is a stable version for caching), and Figgy manifests with
  # thousands of canvases are megabytes of very repetitive JSON that gzip
  # shrinks ~10x. STORAGE EXTERNAL: out of line, but no pointless second
  # compression by TOAST.
  def change do
    create table(:item_manifests, primary_key: false) do
      add :item_id, references(:items, type: :text, on_delete: :delete_all),
        primary_key: true,
        null: false

      add :source_url, :text, null: false
      add :body_gz, :binary, null: false
      # SHA-256 (hex) and size of the uncompressed body
      add :sha256, :text, null: false
      add :byte_size, :integer, null: false
      # validators from the response, for conditional refreshes
      add :etag, :text
      add :last_modified, :text
      add :fetched_at, :utc_datetime, null: false
      timestamps()
    end

    create index(:item_manifests, [:source_url])

    execute "ALTER TABLE item_manifests ALTER COLUMN body_gz SET STORAGE EXTERNAL",
            "SELECT 1"
  end
end
