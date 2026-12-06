defmodule GlamScribe.Repo.Migrations.AddPagesCanvasIdIndex do
  @moduledoc """
  `GET /iiif/annotations?canvas=` finds a page by its source canvas id on
  every view of a canvas in a viewer whose manifest references us. Partial:
  only finished pages are ever served, and the index stays small. Built
  concurrently so a large `pages` table isn't locked against writes.
  """
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def change do
    create index(:pages, [:canvas_id], where: "status = 'done'", concurrently: true)
  end
end
