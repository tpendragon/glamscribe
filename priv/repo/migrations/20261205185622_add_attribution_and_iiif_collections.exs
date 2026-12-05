defmodule GlamScribe.Repo.Migrations.AddAttributionAndIiifCollections do
  use Ecto.Migration

  # Items: the holding library's own page for the item and the archive that
  # holds it, as its manifest names them (GlamScribe.IIIF.Attribution).
  #
  # Collections: besides digital-collections.princeton.edu's (`kind`
  # "digital_collections", paged through its search by `filter`), a IIIF
  # Collection someone requested ("iiif": no filter; its members come in as
  # requests, GlamScribe.ManifestRequests, each linked to it by the
  # collection request's `collection_id`).
  def change do
    alter table(:items) do
      add :homepage, :text
      add :holding, :text
    end

    alter table(:collections) do
      add :kind, :string, null: false, default: "digital_collections"
      modify :filter, :text, null: true, from: {:text, null: false}
    end

    create unique_index(:collections, [:source_url],
             where: "kind = 'iiif'",
             name: :collections_iiif_source_url_index
           )

    alter table(:manifest_requests) do
      add :collection_id, references(:collections, on_delete: :nilify_all)
    end

    create index(:manifest_requests, [:collection_id])
  end
end
