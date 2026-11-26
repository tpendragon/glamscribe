defmodule OcrRunner.Repo.Migrations.CreateCore do
  use Ecto.Migration

  def change do
    create table(:items, primary_key: false) do
      add :id, :string, primary_key: true
      add :label, :string
      add :manifest_url, :string, null: false
      add :metadata, :map, default: %{}
      add :viewing_direction, :string
      add :pipeline, :string
      add :status, :string, default: "pending"
      add :page_count, :integer, default: 0
      add :route, :map, default: %{}
      timestamps()
    end

    create table(:pages) do
      add :item_id, references(:items, type: :string, on_delete: :delete_all), null: false
      add :canvas_index, :integer, null: false
      add :canvas_id, :string
      add :label, :string
      add :image_service, :string
      add :width, :integer
      add :height, :integer
      add :status, :string, default: "pending"
      add :pipeline, :string
      add :text, :text
      add :regions, {:array, :map}, default: []
      add :stats, :map, default: %{}
      add :error, :text
      timestamps()
    end

    create unique_index(:pages, [:item_id, :canvas_index])
    create index(:pages, [:status])

    create table(:eval_runs) do
      add :pipeline, :string, null: false
      add :notes, :text
      add :config, :map, default: %{}
      add :summary, :map, default: %{}
      add :status, :string, default: "running"
      timestamps()
    end

    create table(:eval_results) do
      add :eval_run_id, references(:eval_runs, on_delete: :delete_all), null: false
      add :page_key, :string, null: false
      add :category, :string
      add :cer, :float
      add :wer, :float
      add :bow_f1, :float
      add :elapsed_ms, :integer
      add :output, :text
      add :regions, {:array, :map}, default: []
      add :stats, :map, default: %{}
      timestamps()
    end

    create index(:eval_results, [:eval_run_id])
    create index(:eval_results, [:page_key])
  end
end
