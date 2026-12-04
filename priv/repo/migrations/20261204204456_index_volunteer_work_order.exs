defmodule GlamScribe.Repo.Migrations.IndexVolunteerWorkOrder do
  @moduledoc """
  Indexes for handing out volunteer work from the book nearest to finished
  first (`GlamScribe.Volunteer.lease/2`) without reading every open page:
  books in progress by pages left, then each book's open pages: all of
  them, by pipeline (readers), and those not yet sorted (sorters), and the
  hidden test pages not yet sorted. And a volunteer's own leases, which
  every lease looks up (to release extras).
  """
  use Ecto.Migration

  @open "status IN ('offered', 'leased')"

  def change do
    create index(:items, ["(page_count - pages_done)", :id],
             where: "status IN ('queued', 'processing')",
             name: :items_open_pages_left_index
           )

    create index(:pages, [:item_id, :canvas_index], where: @open, name: :pages_open_index)

    create index(:pages, [:item_id, "(route->>'pipeline')", :canvas_index],
             where: @open,
             name: :pages_open_pipeline_index
           )

    create index(:pages, [:item_id, :canvas_index],
             where: "#{@open} AND (route IS NULL OR route = 'null'::jsonb)",
             name: :pages_open_unrouted_index
           )

    create index(:pages, [:item_id, :canvas_index],
             where: "gold_text IS NOT NULL",
             name: :pages_gold_index
           )

    create index(:pages, [:leased_by], where: "leased_by IS NOT NULL")
  end
end
