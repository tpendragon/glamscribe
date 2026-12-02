defmodule GlamScribe.Repo.Migrations.LibraryBrowsing do
  @moduledoc """
  Columns and indexes for browsing a large public library (thousands of
  items, tens of thousands of pages) without aggregating `pages` per request.

    * `items.pages_done` — kept in step with `pages.status` by a trigger, so
      every code path that finishes (or re-opens) a page updates it, and the
      index page reads progress straight off `items`.
    * Generated columns derived from it and from item metadata:
      `ocr_state` (done / in_progress / waiting), `progress_bp` (basis points,
      an integer so keyset cursors compare exactly), `sort_title` (lower-cased,
      leading punctuation and English articles dropped) and `languages`
      (metadata "Language", split on "; ").
    * Keyset indexes per sort order, a trigram index for title search, and a
      GIN index for the language filter.
  """
  use Ecto.Migration

  def up do
    execute "CREATE EXTENSION IF NOT EXISTS pg_trgm"

    alter table(:items) do
      add :pages_done, :integer, null: false, default: 0
    end

    execute """
    ALTER TABLE items
      ADD COLUMN ocr_state text GENERATED ALWAYS AS (
        CASE
          WHEN page_count > 0 AND pages_done >= page_count THEN 'done'
          WHEN pages_done > 0 THEN 'in_progress'
          ELSE 'waiting'
        END
      ) STORED,
      ADD COLUMN progress_bp integer GENERATED ALWAYS AS (
        CASE WHEN page_count > 0 THEN LEAST(pages_done * 10000 / page_count, 10000) ELSE 0 END
      ) STORED,
      ADD COLUMN sort_title text GENERATED ALWAYS AS (
        lower(regexp_replace(coalesce(label, ''), '^[^[:alnum:]]*((the|an|a)[[:space:]]+)?', '', 'i'))
      ) STORED,
      ADD COLUMN languages text[] GENERATED ALWAYS AS (
        string_to_array(
          nullif(btrim(coalesce(metadata->>'Language', metadata->>'language', '')), ''),
          '; '
        )
      ) STORED
    """

    # Backfill before the trigger exists.
    execute """
    UPDATE items i SET pages_done = c.done
    FROM (
      SELECT item_id, count(*) FILTER (WHERE status = 'done') AS done
      FROM pages GROUP BY item_id
    ) c
    WHERE c.item_id = i.id
    """

    execute """
    CREATE FUNCTION items_sync_pages_done() RETURNS trigger AS $$
    BEGIN
      IF TG_OP IN ('UPDATE', 'DELETE') AND OLD.status = 'done' THEN
        UPDATE items SET pages_done = pages_done - 1 WHERE id = OLD.item_id;
      END IF;
      IF TG_OP IN ('UPDATE', 'INSERT') AND NEW.status = 'done' THEN
        UPDATE items SET pages_done = pages_done + 1 WHERE id = NEW.item_id;
      END IF;
      RETURN NULL;
    END
    $$ LANGUAGE plpgsql
    """

    execute """
    CREATE TRIGGER pages_sync_done_insert AFTER INSERT ON pages
      FOR EACH ROW WHEN (NEW.status = 'done') EXECUTE FUNCTION items_sync_pages_done()
    """

    execute """
    CREATE TRIGGER pages_sync_done_delete AFTER DELETE ON pages
      FOR EACH ROW WHEN (OLD.status = 'done') EXECUTE FUNCTION items_sync_pages_done()
    """

    execute """
    CREATE TRIGGER pages_sync_done_update AFTER UPDATE OF status, item_id ON pages
      FOR EACH ROW
      WHEN ((OLD.status = 'done' OR NEW.status = 'done')
            AND (OLD.status IS DISTINCT FROM NEW.status OR OLD.item_id IS DISTINCT FROM NEW.item_id))
      EXECUTE FUNCTION items_sync_pages_done()
    """

    # keyset pagination, one index per sort order (id breaks ties)
    create index(:items, [:inserted_at, :id])
    create index(:items, [:sort_title, :id])
    create index(:items, [:progress_bp, :id])
    create index(:items, [:ocr_state])

    execute "CREATE INDEX items_label_trgm_index ON items USING gin (label gin_trgm_ops)"
    execute "CREATE INDEX items_languages_index ON items USING gin (languages)"
  end

  def down do
    execute "DROP INDEX items_languages_index"
    execute "DROP INDEX items_label_trgm_index"
    drop index(:items, [:ocr_state])
    drop index(:items, [:progress_bp, :id])
    drop index(:items, [:sort_title, :id])
    drop index(:items, [:inserted_at, :id])

    execute "DROP TRIGGER pages_sync_done_update ON pages"
    execute "DROP TRIGGER pages_sync_done_delete ON pages"
    execute "DROP TRIGGER pages_sync_done_insert ON pages"
    execute "DROP FUNCTION items_sync_pages_done()"

    alter table(:items) do
      remove :languages
      remove :sort_title
      remove :progress_bp
      remove :ocr_state
      remove :pages_done
    end
  end
end
