defmodule GlamScribe.Repo.Migrations.AddRawOutputToContributions do
  @moduledoc """
  A reading's raw model output (gzipped), kept when cleaning changed it
  (Chandra's HTML, with a box per block), so it can be parsed again later
  without reading the page again.
  """
  use Ecto.Migration

  def change do
    alter table(:contributions) do
      add :raw_gz, :binary
    end
  end
end
