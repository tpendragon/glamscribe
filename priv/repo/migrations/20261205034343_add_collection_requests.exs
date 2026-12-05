defmodule GlamScribe.Repo.Migrations.AddCollectionRequests do
  use Ecto.Migration

  # A request for a IIIF Collection becomes "collection": it names its
  # members (`label` the collection's title), each requested on its own as a
  # child request (`parent_id`).
  def up do
    alter table(:manifest_requests) do
      add :parent_id, references(:manifest_requests, on_delete: :nilify_all)
      add :label, :text
    end

    create index(:manifest_requests, [:parent_id])
    status_check(~w(pending queued rejected failed collection))
  end

  def down do
    execute "DELETE FROM manifest_requests WHERE status = 'collection'"
    status_check(~w(pending queued rejected failed))
    drop index(:manifest_requests, [:parent_id])

    alter table(:manifest_requests) do
      remove :parent_id
      remove :label
    end
  end

  defp status_check(statuses) do
    drop constraint(:manifest_requests, :manifest_requests_status)

    create constraint(:manifest_requests, :manifest_requests_status,
             check: "status IN (#{Enum.map_join(statuses, ", ", &"'#{&1}'")})"
           )
  end
end
