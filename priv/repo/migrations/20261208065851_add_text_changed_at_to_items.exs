defmodule GlamScribe.Repo.Migrations.AddTextChangedAtToItems do
  @moduledoc """
  When an item's published OCR last changed, for IIIF Change Discovery
  (`GlamScribe.Discovery`).

  An item's published text is its `done` pages' `text` and `regions`
  (`GlamScribe.Dataset`), so it changes when a page becomes `done`, stops
  being `done` (rolled back, re-offered), or a `done` page's text or regions
  change. `pages.updated_at` is no signal: leases, routing and other
  bookkeeping bump it too.

    * `items.text_changed_at` — the last such change (UTC);
    * `items.text_created_at` — the first time a page of it became `done`.

  Both are kept by a trigger on `pages`, like `items.pages_done` (see the
  LibraryBrowsing migration), so every code path that writes page text,
  `update_all`s included, keeps them. `clock_timestamp()`, not `now()`, so
  a long transaction's changes aren't dated to its start.

  Existing items with done pages are backfilled from those pages'
  `updated_at` (the best guess there is): first and last.
  """
  use Ecto.Migration

  def up do
    alter table(:items) do
      add :text_changed_at, :utc_datetime_usec
      add :text_created_at, :utc_datetime_usec
    end

    execute """
    UPDATE items i SET text_changed_at = c.last, text_created_at = c.first
    FROM (
      SELECT item_id, max(updated_at) AS last, min(updated_at) AS first
      FROM pages WHERE status = 'done' GROUP BY item_id
    ) c
    WHERE c.item_id = i.id
    """

    execute """
    CREATE FUNCTION items_touch_text_changed() RETURNS trigger AS $$
    DECLARE
      t timestamp := clock_timestamp() AT TIME ZONE 'UTC';
    BEGIN
      IF TG_OP = 'DELETE' OR (TG_OP = 'UPDATE' AND OLD.item_id IS DISTINCT FROM NEW.item_id) THEN
        UPDATE items SET text_changed_at = t WHERE id = OLD.item_id;
      END IF;
      IF TG_OP IN ('INSERT', 'UPDATE') THEN
        UPDATE items SET
          text_changed_at = t,
          text_created_at = CASE WHEN NEW.status = 'done'
                                 THEN coalesce(text_created_at, t)
                                 ELSE text_created_at END
        WHERE id = NEW.item_id;
      END IF;
      RETURN NULL;
    END
    $$ LANGUAGE plpgsql
    """

    execute """
    CREATE TRIGGER pages_text_changed_insert AFTER INSERT ON pages
      FOR EACH ROW WHEN (NEW.status = 'done') EXECUTE FUNCTION items_touch_text_changed()
    """

    execute """
    CREATE TRIGGER pages_text_changed_delete AFTER DELETE ON pages
      FOR EACH ROW WHEN (OLD.status = 'done') EXECUTE FUNCTION items_touch_text_changed()
    """

    execute """
    CREATE TRIGGER pages_text_changed_update AFTER UPDATE OF status, text, regions, item_id ON pages
      FOR EACH ROW
      WHEN ((OLD.status = 'done') IS DISTINCT FROM (NEW.status = 'done')
            OR (NEW.status = 'done'
                AND (OLD.text IS DISTINCT FROM NEW.text
                     OR OLD.regions IS DISTINCT FROM NEW.regions
                     OR OLD.item_id IS DISTINCT FROM NEW.item_id)))
      EXECUTE FUNCTION items_touch_text_changed()
    """

    # Change Discovery pages: all items, and per institution
    create index(:items, [:text_changed_at, :id], where: "text_changed_at IS NOT NULL")

    create index(:items, [:institution_id, :text_changed_at, :id],
             where: "text_changed_at IS NOT NULL"
           )
  end

  def down do
    drop index(:items, [:institution_id, :text_changed_at, :id])
    drop index(:items, [:text_changed_at, :id])
    execute "DROP TRIGGER pages_text_changed_update ON pages"
    execute "DROP TRIGGER pages_text_changed_delete ON pages"
    execute "DROP TRIGGER pages_text_changed_insert ON pages"
    execute "DROP FUNCTION items_touch_text_changed()"

    alter table(:items) do
      remove :text_created_at
      remove :text_changed_at
    end
  end
end
