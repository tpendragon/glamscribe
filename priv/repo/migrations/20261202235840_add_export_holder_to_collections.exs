defmodule GlamScribe.Repo.Migrations.AddExportHolderToCollections do
  use Ecto.Migration

  # the machine (and Erlang node) whose disk holds the collection's current
  # export (GlamScribe.CollectionExports): downloads landing elsewhere are
  # replayed there
  def change do
    alter table(:collections) do
      add :export_machine, :text
      add :export_node, :text
    end
  end
end
