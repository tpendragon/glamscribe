defmodule GlamScribe.Repo.Migrations.AddInstitutionsAndManifestRequests do
  use Ecto.Migration

  # Institutions whose IIIF manifests the library accepts, keyed by
  # registrable domain (`princeton.edu` for figgy.princeton.edu; see
  # GlamScribe.Institutions.domain_for_host/1), and the public's requests to
  # queue a manifest (GlamScribe.ManifestRequests). Nothing is fetched from a
  # requested URL until an admin approves its domain.
  #
  # Existing items (all ingested by admins) are attributed to the domain of
  # their manifest URL; those domains start out approved.
  def up do
    create table(:institutions) do
      add :domain, :text, null: false
      add :name, :text, null: false
      add :status, :text, null: false, default: "pending"
      add :approved_by, :text
      add :approved_at, :utc_datetime
      timestamps()
    end

    create unique_index(:institutions, [:domain])

    create constraint(:institutions, :institutions_status,
             check: "status IN ('pending', 'approved', 'rejected')"
           )

    alter table(:items) do
      add :institution_id, references(:institutions, on_delete: :nilify_all)
    end

    create index(:items, [:institution_id])

    create table(:manifest_requests) do
      # public handle for the requester's status page (not the serial id)
      add :public_id, :text, null: false
      add :url, :text, null: false
      add :institution_id, references(:institutions, on_delete: :delete_all), null: false
      add :status, :text, null: false, default: "pending"
      add :error, :text
      add :note, :text
      # optional, never shown publicly
      add :email, :text
      # HMAC of the requester's IP (for abuse review), never the address
      add :ip_hash, :text
      add :item_id, references(:items, type: :text, on_delete: :nilify_all)
      add :decided_by, :text
      timestamps()
    end

    create unique_index(:manifest_requests, [:public_id])
    create index(:manifest_requests, [:institution_id, :status])
    create index(:manifest_requests, [:url])
    create index(:manifest_requests, [:inserted_at])

    create constraint(:manifest_requests, :manifest_requests_status,
             check: "status IN ('pending', 'queued', 'rejected', 'failed')"
           )

    # backfill: every item's manifest host -> its institution (approved)
    execute("""
    CREATE TEMP TABLE item_domains ON COMMIT DROP AS
    SELECT id, CASE
             WHEN host LIKE '%.edu' THEN substring(host FROM '([^.]+\\.edu)$')
             ELSE regexp_replace(host, '^www\\.', '')
           END AS domain
    FROM (
      SELECT id, lower(substring(manifest_url FROM '^[A-Za-z][A-Za-z0-9+.-]*://(?:[^@/]*@)?([^/:?#]+)')) AS host
      FROM items
    ) h
    WHERE host IS NOT NULL AND host <> ''
    """)

    execute("""
    INSERT INTO institutions (domain, name, status, approved_by, approved_at, inserted_at, updated_at)
    SELECT d.domain,
           CASE WHEN d.domain = 'princeton.edu' THEN 'Princeton University' ELSE d.domain END,
           'approved', 'migration', now(), now(), now()
    FROM (SELECT DISTINCT domain FROM item_domains WHERE domain IS NOT NULL) d
    ON CONFLICT (domain) DO NOTHING
    """)

    # Princeton is approved even on an empty database
    execute("""
    INSERT INTO institutions (domain, name, status, approved_by, approved_at, inserted_at, updated_at)
    VALUES ('princeton.edu', 'Princeton University', 'approved', 'migration', now(), now(), now())
    ON CONFLICT (domain) DO NOTHING
    """)

    execute("""
    UPDATE items SET institution_id = inst.id
    FROM item_domains d JOIN institutions inst ON inst.domain = d.domain
    WHERE items.id = d.id
    """)
  end

  def down do
    drop table(:manifest_requests)

    alter table(:items) do
      remove :institution_id
    end

    drop table(:institutions)
  end
end
