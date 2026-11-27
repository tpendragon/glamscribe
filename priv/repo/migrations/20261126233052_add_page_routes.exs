defmodule OcrRunner.Repo.Migrations.AddPageRoutes do
  use Ecto.Migration

  def change do
    # Volunteer routing: the page picker runs on a volunteer's machine; the
    # coordinator stores its decision (pipeline, scripts, material, whether a
    # browser model can handle the page, who routed it).
    alter table(:pages) do
      add :route, :map
    end
  end
end
