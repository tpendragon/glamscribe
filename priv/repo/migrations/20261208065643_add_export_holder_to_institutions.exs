defmodule GlamScribe.Repo.Migrations.AddExportHolderToInstitutions do
  use Ecto.Migration

  # the machine (and Erlang node) whose disk holds the institution's current
  # bulk download (GlamScribe.CollectionExports), as for collections
  def change do
    alter table(:institutions) do
      add :export_machine, :text
      add :export_node, :text
    end
  end
end
