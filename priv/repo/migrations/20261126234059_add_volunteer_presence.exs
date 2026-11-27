defmodule OcrRunner.Repo.Migrations.AddVolunteerPresence do
  use Ecto.Migration

  def change do
    # Who is online and which models they host (updated on every lease
    # request), so the queue can say "nobody is running X right now".
    create table(:volunteer_presence, primary_key: false) do
      add :worker, :string, primary_key: true
      add :pipelines, {:array, :string}, null: false
      add :tasks, {:array, :string}, null: false
      add :seen_at, :utc_datetime, null: false
    end
  end
end
