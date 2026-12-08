defmodule GlamScribe.Repo.Migrations.StoreExportMetadataInRows do
  use Ecto.Migration

  # A collection's or institution's current bulk download
  # (GlamScribe.CollectionExports) is described on its row: the stored
  # object's key, sizes, SHA-256s, record count, fingerprint and generation
  # time. It replaces the metadata file beside the export and the machine
  # that held it: with object storage every machine sees the same object.
  # Existing exports are regenerated on the next request.
  def change do
    for table <- [:collections, :institutions] do
      alter table(table) do
        add :export, :map
        remove :export_machine, :text
        remove :export_node, :text
      end
    end
  end
end
