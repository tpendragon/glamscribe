defmodule OcrRunner.Repo.Migrations.AddGoldPages do
  use Ecto.Migration

  def change do
    # Known-correct transcription (from the eval set). Gold pages are mixed
    # into volunteer leases to measure each worker's accuracy.
    alter table(:pages) do
      add :gold_text, :text
    end
  end
end
