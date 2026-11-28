defmodule OcrRunner.Repo.Migrations.CreateRoutingApprovals do
  use Ecto.Migration

  # Approved routing choices per kind of page (OcrRunner.RoutingPolicy), one
  # row per approval: the latest row per cell is in force, older rows are the
  # history. The checked-in priv/routing/approved.json is the baseline.
  def change do
    create table(:routing_approvals) do
      add :cell_id, :string, null: false
      add :accurate, :string, null: false
      add :volunteer, :string, null: false
      add :read, :map
      add :evidence, :map, default: %{}
      add :approved_by, :string
      timestamps(updated_at: false)
    end

    create index(:routing_approvals, [:cell_id, :inserted_at])
  end
end
