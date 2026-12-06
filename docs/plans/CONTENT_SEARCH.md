# IIIF Content Search for items (plan, not built)

Search inside one item's OCR, so Mirador, UV and Clover can search a book.
Cheap to run (Postgres only: no Solr or Elasticsearch), fast, and useful in
every script we read.

## Facts it rests on

- The database is Postgres 16. `pg_trgm` is installed; `unaccent` is
  available but we don't need it. Postgres has no CJK text-search config.
- Our manifests are Presentation 3 (`lib/glam_scribe/iiif/fork.ex`) and have
  no `service` yet.
- Geometry: region / model-block boxes only, with no lines or words. Pages read whole
  get one annotation on the whole canvas. In dev, all done pages are
  whole-page reads, so many hits will target the whole canvas.
- Text volume: about 1.7 KB per page; the largest item has 630 pages.
- Many code paths write `pages` (several with `update_all`), so the index is
  fed by a **database trigger**, not by Elixir hooks.

## Design

**Serve Search 1.0 and 2.0 from one core.** Mirador 3/4 and UV use
`SearchService1`. Clover and newer Presentation 3 tools use `SearchService2`. One
matcher feeds two JSON builders.

**Matching: folded substring search scoped to the item; no full-text index in
v1.** A btree on `item_id` plus `strpos(folded, term)` over one item's
segments takes single-digit milliseconds, and works the same for every
script, CJK included. Hits come in document order (canvas, then reading
order, then offset), which is what viewers show, so there's no ranking.

**Folding happens in Elixir (`GlamScribe.Search.Fold`) and is stored in a `folded`
column.** Queries fold through the same function. An offset map lets snippets
and matches show the original text.

- NFKC, then downcase, then strip combining marks in Latin, Greek
  (polytonic → plain), Cyrillic titlo, Hebrew points and Arabic harakat.
  Keep kana voicing marks (が ≠ か) and Indic marks.
- Maps: ς→σ, ß→ss, Arabic alef forms → ا, ى→ي, tatweel dropped. Optional:
  pre-reform Russian (ѣ→е, і→и, ѳ→ф, ѵ→и), ё→е. Keep й.
- Drop zero-width characters and soft hyphens. Join line-end hyphenation.
  Punctuation becomes spaces, and runs of whitespace collapse.

**Query semantics.** Terms and quoted phrases.

- Terms are ANDed per canvas. Hits are every occurrence on matching canvases.
- An unquoted term matches at a word start (a prefix): "москв" finds Москва
  and Москве, and "cat" doesn't find "scatter". A quoted term needs a boundary at both ends.
- Han, kana, Thai and other scripts written without spaces need no boundary.
  Arabic and Hebrew skip the start check, because particles attach to words.
- Limits: `q` ≤ 200 characters, ≤ 8 terms, terms of at least 2 characters (1 for Han),
  at most 1,000 hits, pages of 200.

**Hit targets.**

1. A region or model block: `canvas#xywh=…`, the same box as its annotation.
2. A whole page: `canvas#xywh=0,0,W,H`, since Mirador needs a fragment to
   zoom.
3. Optional, off by default: an estimated line box inside a block, from its
   `\n` count. Evaluate it on real pages first; Chandra reflows paragraphs.

**Freshness: trigger → `search_stale` queue → indexer.**

- `GlamScribe.Search.Indexer` (a GenServer) drains the queue every 10 s with
  `DELETE … FOR UPDATE SKIP LOCKED … RETURNING`, in batches of 200. That's
  safe across machines.
- `Search.ensure_indexed(item_id)` drains that item's stale pages before a
  search, so results always agree with the item's `Last-Modified`.
- `@index_rev` works like `Dataset`'s `@format_rev`: older segments are queued
  again at startup, so changing the folding rules needs no migration.
- The indexer reads pages `FOR SHARE`, so a concurrent reset waits for it, and
  the reset's trigger then deletes the segments.

**Segments come from the annotation builder.** Add
`Annotations.segments(record)` and rewrite `annotations/3` on top of it, so
hit ids and boxes equal the AnnotationPage's. Search leaves out furniture
(page numbers).

**Hits** are one synthetic annotation per match:
`#{canvas}/annotation/#{key}/match/#{offset}`, whose body is the matched
*original* text, not the whole block.

**Caching.** A weak ETag from (item last_modified, done pages, index_rev,
normalized q, page, version), checked *before* querying, so a 304 costs one
small query. `public, max-age=60`. There's no server-side result cache:
`ResponseCache` is shared with manifests.

**Rate limits.** A `:search` mode in `Plugs.RateLimit` with its own key
(120/min/IP; autocomplete 300). Each search runs with
`SET LOCAL statement_timeout = '2s'`. CORS comes before the limit, so 429s
can be read cross-origin.

**Advertising.** A manifest `service` entry (SearchService1 + AutoComplete1,
SearchService2 + AutoComplete2) once at least one page is done. The lookup
response adds `iiif.search`.

**Autocomplete (phase 1.5).** A prefix of at least 3 characters gets the
top 10 folded tokens starting with it, each shown in its commonest original
spelling. None for CJK.

**Cross-collection search (later).** A `tokens tsvector` built in Elixir
(folded words plus CJK character bigrams), with a GIN index, `simple`
tsqueries using `<->` for phrases, and `ts_rank_cd`. Optionally a
per-language stemmed tsvector. Bumping `index_rev` backfills it.

## Schema sketch

```elixir
create table(:search_segments) do
  add :item_id, references(:items, type: :string, on_delete: :delete_all), null: false
  add :page_id, references(:pages, on_delete: :delete_all), null: false
  add :canvas_index, :integer, null: false
  add :ord, :integer, null: false          # reading order within the page
  add :anno_key, :text, null: false        # "r3" | "page"
  add :label, :text
  add :x, :integer; add :y, :integer; add :w, :integer; add :h, :integer
  add :text, :text, null: false            # original, for snippets
  add :folded, :text, null: false
  add :index_rev, :smallint, null: false
end
create unique_index(:search_segments, [:item_id, :canvas_index, :ord])
create index(:search_segments, [:page_id])

create table(:search_stale, primary_key: false) do
  add :page_id, references(:pages, on_delete: :delete_all), primary_key: true
  add :item_id, :text, null: false
  add :queued_at, :utc_datetime_usec, null: false, default: fragment("now()")
end
```

```sql
CREATE FUNCTION pages_search_stale() RETURNS trigger AS $$
BEGIN
  IF NEW.status = 'done' THEN
    INSERT INTO search_stale (page_id, item_id, queued_at) VALUES (NEW.id, NEW.item_id, now())
    ON CONFLICT (page_id) DO UPDATE SET queued_at = excluded.queued_at, item_id = excluded.item_id;
  ELSIF TG_OP = 'UPDATE' AND OLD.status = 'done' THEN
    DELETE FROM search_segments WHERE page_id = NEW.id;
    DELETE FROM search_stale WHERE page_id = NEW.id;
  END IF;
  RETURN NULL;
END $$ LANGUAGE plpgsql;

CREATE TRIGGER pages_search_insert AFTER INSERT ON pages
  FOR EACH ROW WHEN (NEW.status = 'done') EXECUTE FUNCTION pages_search_stale();
CREATE TRIGGER pages_search_update
  AFTER UPDATE OF status, text, regions, item_id, canvas_index, width, height ON pages
  FOR EACH ROW WHEN ((OLD.status = 'done' OR NEW.status = 'done') AND
    (OLD.status, OLD.text, OLD.regions, OLD.item_id, OLD.canvas_index, OLD.width, OLD.height)
      IS DISTINCT FROM (NEW.status, NEW.text, NEW.regions, NEW.item_id, NEW.canvas_index, NEW.width, NEW.height))
  EXECUTE FUNCTION pages_search_stale();

INSERT INTO search_stale (page_id, item_id) SELECT id, item_id FROM pages WHERE status = 'done';
```

The `IS DISTINCT FROM` guard is needed because the ingest upsert always sets
width and height.

## Query translation

1. `Search.Query.parse(q)` returns folded terms and phrases, plus what it ignored.
2. Candidate SQL: restrict to canvases where every term occurs
   (`GROUP BY canvas_index HAVING bool_or(strpos(folded, $n) > 0) AND …`),
   then select segments containing any term, ordered by `canvas_index, ord`,
   without the `text` column.
3. Pass A, in Elixir over the folded text: `:binary.matches/2`, the boundary
   rules, then the cap. This gives `total` and the current page's slice.
4. Pass B, the current page only: fetch `text`, map folded ranges back to the
   original, and cut `before` / `after` at whitespace (about 50 graphemes).
5. `motivation`, `date`, `user` are reported in `ignored`. Paging is `page=N`.

## Response shapes

- v1: `sc:AnnotationList` with `within` (`sc:Layer`, `total`, `ignored`),
  `resources` (`oa:Annotation`, `cnt:ContentAsText`, `on: canvas#xywh`) and
  `hits` (`search:Hit` with `match`, `before`, `after`).
- v2: `AnnotationPage` with `partOf` (`AnnotationCollection`, `total`),
  `items` (supplementing `TextualBody` annotations) and `annotations` (a
  page of `highlighting` annotations with a `TextQuoteSelector`).
- Autocomplete: v1 `search:TermList`; v2 `TermPage`.

## Files

Create `lib/glam_scribe/search.ex`, `search/fold.ex`, `search/query.ex`,
`search/segment.ex`, `search/indexer.ex`, `lib/glam_scribe/iiif/search_response.ex`,
`lib/glam_scribe_web/controllers/iiif_search_controller.ex` and the migration.
Change `iiif/annotations.ex` (`segments/1`), `iiif/fork.ex` (`service`),
`data_links.ex`, `router.ex` (a `:public_search` pipeline with CORS and then
RateLimit), `plugs/rate_limit.ex`, `application.ex`, the lookup controller
(`iiif.search`), the `/data` docs and `config/test.exs` (indexer `:manual`).

## Tests

Fold (each script's rules, offset maps landing on grapheme boundaries), query
parsing, indexer and trigger (insert, `update_all`, resets, no-op updates,
gold skipped, keys equal annotation ids, `index_rev` re-queues, cascade),
search semantics (AND per canvas, prefix vs quoted, Arabic `ال`, Japanese
substring, order, cap, original diacritics in snippets), response shapes, and
the controller (content types, CORS, 404s, 304 without querying via
`QueryCounter`, 429, paging). Extend the fork, IIIF controller and lookup
tests.

## Size

About 4.5–5 KB per page (original plus folded text, plus btree): ~50 MB per
10k pages, ~500 MB per 100k, ~5 GB per 1M. At 1M, drop `text` and read the
originals from `pages` in pass B. A search of a 1,000-page item takes about
5–15 ms of strpos.

## Open questions

1. Test viewer support: Mirador with `SearchService1` in a Presentation 3
   manifest, and the exact v2 shape Clover expects.
2. Folding choices: pre-reform Russian, early-modern u/v and i/j,
   kyūjitai→shinjitai, traditional→simplified Chinese.
3. Multi-term queries: AND per canvas or per block? Fall back to OR?
4. Estimated line boxes: worth it at all?
5. Do `canvas_index` and the fork's canvas order always agree?
6. Should hits optionally target the source manifest's canvases, as
   `/iiif/items/:id/transcription.json` now does?
7. Advertise search once any page is done, or only when the item is complete?
8. Per-language stemming in v1.5, or wait for collection search?
9. Is 300/min right for autocomplete, given Mirador's debounce?
