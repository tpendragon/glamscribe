defmodule OcrRunner.Repo.Migrations.AddVolunteerContributions do
  use Ecto.Migration

  def change do
    # A page is a unit of distributed work: leased to one worker at a time,
    # until `replication` independent contributions have come back.
    alter table(:pages) do
      add :leased_by, :string
      add :lease_expires_at, :utc_datetime
      add :replication, :integer, default: 1
    end

    create table(:contributions) do
      add :page_id, references(:pages, on_delete: :delete_all), null: false
      add :worker, :string, null: false
      add :pipeline, :string
      add :text, :text
      add :regions, :map, default: "[]"
      # models, runtimes, route, client version, timings
      add :provenance, :map, default: "{}"
      # submitted | accepted | rejected | disputed
      add :status, :string, default: "submitted"
      # CER against the other contribution(s), when replicated
      add :agreement_cer, :float
      timestamps()
    end

    create index(:contributions, [:page_id])
    create unique_index(:contributions, [:page_id, :worker])
  end
end
