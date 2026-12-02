defmodule GlamScribe.Repo.Migrations.AddAccurateReadToRoutingApprovals do
  use Ecto.Migration

  # the accurate pick may now be a browser pipeline, with its own read
  def change do
    alter table(:routing_approvals) do
      add :accurate_read, :map
    end
  end
end
