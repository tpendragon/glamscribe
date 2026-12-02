defmodule GlamScribe.Repo.Migrations.CreateCollections do
  use Ecto.Migration

  # Collections from digital-collections.princeton.edu queued for OCR as a
  # whole. Items can belong to several collections, hence the join table.
  def change do
    create table(:collections) do
      add :slug, :text, null: false
      add :title, :text
      add :source_url, :text
      # the site's search facet value (filter[collection][]=...)
      add :filter, :text, null: false
      add :status, :string, null: false, default: "queued"
      # items the site reports for the collection
      add :item_count, :integer, null: false, default: 0
      # progress of the latest run (new items ingested / already present /
      # failed to ingest)
      add :ingested_count, :integer, null: false, default: 0
      add :skipped_count, :integer, null: false, default: 0
      add :failed_count, :integer, null: false, default: 0
      # next search results page to fetch: a retried job resumes from here
      add :next_page, :integer, null: false, default: 1
      add :error, :text
      add :completed_at, :utc_datetime
      timestamps()
    end

    create unique_index(:collections, [:slug])
    create index(:collections, [:status])

    create table(:collection_items, primary_key: false) do
      add :collection_id, references(:collections, on_delete: :delete_all),
        null: false,
        primary_key: true

      add :item_id, references(:items, type: :text, on_delete: :delete_all),
        null: false,
        primary_key: true

      timestamps(updated_at: false)
    end

    create index(:collection_items, [:item_id])
  end
end
