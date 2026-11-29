defmodule OcrRunner.Repo.Migrations.CreateSchema do
  use Ecto.Migration

  # The whole schema for Postgres, squashed from the SQLite-era migrations
  # (dev data is copied over with `mix ocr.import_sqlite`, not replayed).
  #
  # Free-form and URL columns are `text` (Postgres `varchar(255)` would cut
  # long labels and IIIF URLs). Map columns are `jsonb`; region lists are a
  # single `jsonb` array (not `jsonb[]`), so SQL can use jsonb operators on
  # them and the Ecto `{:array, :map}` fields load as plain lists.
  def change do
    create table(:items, primary_key: false) do
      add :id, :text, primary_key: true
      add :label, :text
      add :manifest_url, :text, null: false
      add :metadata, :map, default: %{}
      add :viewing_direction, :string
      add :pipeline, :string
      add :status, :string, default: "pending"
      add :page_count, :integer, default: 0
      add :route, :map, default: %{}
      timestamps()
    end

    create index(:items, [:status])

    # A page is a unit of distributed work: leased to one worker at a time,
    # until `replication` independent contributions have come back.
    create table(:pages) do
      add :item_id, references(:items, type: :text, on_delete: :delete_all), null: false
      add :canvas_index, :integer, null: false
      add :canvas_id, :text
      add :label, :text
      add :image_service, :text
      add :width, :integer
      add :height, :integer
      add :status, :string, default: "pending"
      add :pipeline, :string
      add :text, :text
      add :regions, :map, default: fragment("'[]'::jsonb")
      add :stats, :map, default: %{}
      add :error, :text
      add :leased_by, :string
      add :lease_expires_at, :utc_datetime
      add :replication, :integer, default: 1
      # Known-correct transcription (from the eval set). Gold pages are mixed
      # into volunteer leases to measure each worker's accuracy.
      add :gold_text, :text
      # Volunteer routing: the page picker's decision (pipeline, scripts,
      # material, whether a browser model can handle it, who routed it).
      add :route, :map
      timestamps()
    end

    create unique_index(:pages, [:item_id, :canvas_index])
    create index(:pages, [:item_id, :status])
    create index(:pages, [:status])
    # volunteer leases filter on the routed pipeline
    create index(:pages, ["(route->>'pipeline')"], name: :pages_route_pipeline_index)

    create table(:eval_runs) do
      add :pipeline, :string, null: false
      add :notes, :text
      add :config, :map, default: %{}
      add :summary, :map, default: %{}
      add :status, :string, default: "running"
      timestamps()
    end

    create index(:eval_runs, [:status])

    create table(:eval_results) do
      add :eval_run_id, references(:eval_runs, on_delete: :delete_all), null: false
      add :page_key, :string, null: false
      add :category, :string
      add :cer, :float
      add :wer, :float
      add :bow_f1, :float
      add :elapsed_ms, :integer
      add :output, :text
      add :regions, :map, default: fragment("'[]'::jsonb")
      add :stats, :map, default: %{}
      timestamps()
    end

    create index(:eval_results, [:eval_run_id, :page_key])
    create index(:eval_results, [:page_key])

    create table(:contributions) do
      add :page_id, references(:pages, on_delete: :delete_all), null: false
      add :worker, :string, null: false
      add :pipeline, :string
      add :text, :text
      add :regions, :map, default: fragment("'[]'::jsonb")
      # models, runtimes, route, client version, timings
      add :provenance, :map, default: %{}
      # submitted | accepted | rejected | disputed | superseded
      add :status, :string, default: "submitted"
      # CER against the other contribution(s), when replicated
      add :agreement_cer, :float
      timestamps()
    end

    create index(:contributions, [:page_id])
    create index(:contributions, [:worker])

    # One live reading per worker per page; a reading superseded by a re-run
    # doesn't stop the same worker reading the page again.
    create unique_index(:contributions, [:page_id, :worker],
             where: "status != 'superseded'",
             name: :contributions_page_id_worker_index
           )

    # Self-registered volunteers. Only a SHA-256 of the token is stored.
    create table(:volunteer_accounts) do
      add :name, :string, null: false
      add :token_hash, :string, null: false
      timestamps()
    end

    create unique_index(:volunteer_accounts, [:name])
    create unique_index(:volunteer_accounts, [:token_hash])

    # Who is online and which models they host (updated on every lease
    # request), so the queue can say "nobody is running X right now".
    create table(:volunteer_presence, primary_key: false) do
      add :worker, :string, primary_key: true
      add :pipelines, {:array, :string}, null: false
      add :tasks, {:array, :string}, null: false
      add :seen_at, :utc_datetime, null: false
    end

    # Approved routing choices per kind of page (OcrRunner.RoutingPolicy), one
    # row per approval: the latest row per cell is in force, older rows are the
    # history. The checked-in priv/routing/approved.json is the baseline.
    create table(:routing_approvals) do
      add :cell_id, :string, null: false
      add :accurate, :string, null: false
      add :volunteer, :string, null: false
      add :read, :map
      add :evidence, :map, default: %{}
      add :approved_by, :string
      timestamps(updated_at: false)
    end

    create index(:routing_approvals, [:cell_id, :inserted_at])
  end
end
