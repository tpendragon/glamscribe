defmodule GlamScribe.Repo.Migrations.AddObanJobs do
  use Ecto.Migration

  def up, do: Oban.Migration.up(version: 14)

  # Rolls back to before Oban (version 1 is the first Oban migration).
  def down, do: Oban.Migration.down(version: 1)
end
