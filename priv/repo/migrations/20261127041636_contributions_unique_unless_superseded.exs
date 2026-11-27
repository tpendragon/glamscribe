defmodule OcrRunner.Repo.Migrations.ContributionsUniqueUnlessSuperseded do
  use Ecto.Migration

  # One live reading per worker per page; a reading superseded by a re-run
  # doesn't stop the same worker reading the page again.
  def change do
    drop unique_index(:contributions, [:page_id, :worker])

    create unique_index(:contributions, [:page_id, :worker],
             where: "status != 'superseded'",
             name: :contributions_page_id_worker_index
           )
  end
end
