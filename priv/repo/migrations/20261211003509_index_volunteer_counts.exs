defmodule GlamScribe.Repo.Migrations.IndexVolunteerCounts do
  @moduledoc """
  Indexes for the counts every worker's demand poll and the contribute
  page take (`GlamScribe.Volunteer.demand/2`, `summary/1`), which read the
  whole pages table otherwise: open pages already sorted, by pipeline and
  the router's reason (a small share of the open pages), and the pages
  volunteers finished.

  Built concurrently: the pages table stays writable meanwhile.
  """
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def change do
    create index(:pages, ["(route->>'pipeline')", "(route->>'reason')", :item_id],
             where:
               "status IN ('offered', 'leased') AND NOT (route IS NULL OR route = 'null'::jsonb)",
             name: :pages_open_routed_index,
             concurrently: true
           )

    create index(:pages, [:item_id],
             where: "pipeline LIKE 'volunteer:%'",
             name: :pages_volunteer_done_index,
             concurrently: true
           )
  end
end
