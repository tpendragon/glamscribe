# Plan: putting OCR runner on the internet

Status: **done, archived** (2026-11-29). Kept for the decisions it records;
"What exists today" below describes the starting point (SQLite, 78.8%
coverage), not the current app, which runs on Postgres with 100% line
coverage enforced. Branch base: `collaborative-ocr`.

## What exists today (relevant facts)

- Phoenix 1.8 + LiveView, **SQLite** (`ecto_sqlite3`, `Oban.Engines.Lite`),
  9 migrations, ~13k lines in `lib/`, 448 tests, **78.8% line coverage**
  (`mix test --cover`).
- SQLite-only SQL to port: `json_extract`, `json_each`, `RANDOM()`,
  `instr` (`lib/ocr_runner/volunteer.ex`, `routing_policy.ex`); Mix tasks
  start `:ecto_sqlite3` by name.
- No auth for people. Anyone can ingest manifests (`LibraryLive`),
  reprocess with any pipeline (`ItemLive`), queue/cancel evals
  (`EvalQueueLive`), approve routing (`EvalRoutingLive`). Volunteer
  workers use bearer tokens (`Plugs.WorkerAuth`), self-issued on `/contribute`.
- Public output today: `GET /api/v1/items/:id/pages.jsonl`
  (`OcrRunner.Dataset`, schema `ocr_runner.page/1`) and
  `/items/:id/text.txt`.
- The coordinator itself runs ONNX (Ortex) for the router, script and layout
  models; weights come from `mix ocr.fetch_models page-models`.
- Contribute page shows a "Queued for the command-line worker" group and
  command-line-worker copy.
- No Dockerfile, no CI, no release overlays.
- Eval data (≈165 runs, the routing evidence) lives only in
  `ocr_runner_dev.db`.

## Decisions (defaults; change any of them)

| Topic | Default |
|---|---|
| Database | Postgres 16; local via **Lando** (`.lando.yml`, like dpul-collections); CI via a service container; prod via Fly Postgres (or any `DATABASE_URL`) |
| Oban | `Oban.Engines.Basic` on Postgres |
| Admin login | Google OAuth (`ueberauth` + `ueberauth_google`); admins = `ADMIN_EMAILS` env (default `treydt@gmail.com`), checked on verified email; session cookie; no other user accounts |
| What admins only can do | add manifests / queue collections, reprocess, choose non-browser pipelines, queue/cancel evals, approve routing, Oban/LiveDashboard, issue command-line-worker tokens |
| What everyone can do | browse library, read items, view evals & routing evidence, download outputs, contribute from a browser |
| Non-browser pipelines | hidden from the public UI; public sees only "waiting for a model that can't run in a browser yet"; leases for non-browser pipelines require an admin-issued worker token |
| Output format | versioned `ocr_runner.page/2` JSONL (documented JSON Schema, served at `/schema`), plus per item: plain text, IIIF annotations; per collection: bulk JSONL (streamed) |
| IIIF | a forked Presentation 3 manifest per item (`/iiif/items/:id/manifest.json`) whose canvases carry `supplementing` annotation pages (line/region text with `xywh` targets), openable in Clover; "Open in Clover" link |
| Deploy | Docker image (multi-stage, Debian slim, release with `bin/server` + `bin/migrate`), built and pushed to GHCR by GitHub Actions; `fly.toml` for fly.io; image works anywhere with `DATABASE_URL`, `SECRET_KEY_BASE`, `PHX_HOST`, Google creds |
| CI | GitHub Actions: format check, `compile --warnings-as-errors`, tests against Postgres with **excoveralls at 100%** (minimum_coverage 100, short justified skip list), Docker build (push only on `main`), Grype scan like dpul-collections |
| Coverage | 100% of `lib/` except generated boilerplate (`telemetry.ex`, `release.ex`, `*_web.ex` macros) listed in `coveralls.json` |
| Existing data | eval runs/results and routing approvals carried into Postgres by a one-off `mix ocr.import_sqlite`; library and volunteer accounts start fresh |

## Work packages

Order matters where noted; parallel packages run in separate git worktrees.

### P1. Postgres (first; everything else builds on it)
- `postgrex`, drop `ecto_sqlite3`; Repo adapter; config for dev (Lando
  port), test (`MIX_TEST_PARTITION`), prod (`DATABASE_URL`).
- `.lando.yml` with `database: postgres:16` (+ test db), README setup.
- Port SQLite SQL: `json_extract` → `->>`, `json_each` → `jsonb_array_elements_text`
  (or arrays), `RANDOM()` → `random()`, `instr` → `strpos`/`position`;
  map columns to `jsonb`; review `{:array, :map}` columns.
- Fresh migration set squashed for Postgres (dev data comes via the
  importer, not old migrations).
- Oban Basic engine + Oban migration.
- `mix ocr.import_sqlite PATH` to copy eval runs/results and routing approvals from the SQLite dev db (library and volunteers start fresh).
- All tests green on Postgres.

### P2. Admin auth (after P1)
- Ueberauth Google routes `/auth/google`, `/auth/google/callback`, `/logout`.
- `OcrRunnerWeb.UserAuth`: session, `on_mount :require_admin`, plug
  `:require_admin`; `current_scope` per Phoenix 1.8 conventions.
- Gate: ingest form + collection queueing, reprocess, pipeline picker,
  eval queue actions, routing approve buttons, `/oban`, `/dev/dashboard`.
  Read-only views stay public with the controls hidden.
- Admin-issued worker tokens (flag on `volunteer_accounts`); non-browser
  leases only for those.
- Tests for every gate (anonymous, non-admin Google user, admin).

### P3. Digital Collections queueing (after P1; parallel with P2)
- `OcrRunner.DigitalCollections`: resolve a collection URL/slug on
  digital-collections.princeton.edu, page through its search JSON, yield
  Figgy manifest URLs (logic already sketched in `router/sample.py`).
- Oban job per collection: ingest items in batches, idempotent, progress
  visible; collection recorded on items for browsing/filtering/bulk export.
- Admin UI: "Queue collection" with a preview count.

### P4. Outputs & IIIF (after P1; parallel)
- `ocr_runner.page/2` record (stable keys, bbox as `[x, y, w, h]` in
  full-res pixels, region labels, reading order, model + route provenance,
  checksum), JSON Schema file, docs page.
- Downloads: item JSONL / TXT / annotations; collection JSONL streamed;
  links on item and library pages; caching headers / ETags.
- Forked IIIF manifest with `supplementing` AnnotationPages; Clover link;
  validate against the IIIF Presentation 3 validator in tests (fixture).

### P5. Library browsing (after P1; parallel)
- Paginated, indexed queries (no N+1; counts via aggregates), search by
  title, filter by collection/language/status, thumbnails via IIIF,
  keyset pagination, LiveView streams. Item page virtualised page list.
- Indexes added in P1 migrations where needed.

### P6. Public/non-browser presentation (after P2)
- Contribute page: remove command-line-worker copy and the CLI group for
  the public; show "waiting for a model that can't run in a browser" count.
- Model picker on item/library only for admins.

### P7. Docker, fly.io, CI (parallel from the start; finalised after P1)
- `Dockerfile` (based on dpul-collections'), `.dockerignore`, release
  overlays (`server`, `migrate`), page models fetched at build
  (`mix ocr.fetch_models page-models`, sha-verified), Ortex runtime libs.
- `fly.toml` (health check, release_command migrate, volume for the image
  cache or cache disabled), deploy notes; nothing deployed by an agent.
- `.github/workflows/ci.yml` (format, warnings, tests+coverage on
  Postgres service, Docker build) and `build-docker-image.yml` (GHCR push on
  main, Grype scan).

### P8. Coverage to 100% (last code package)
- `excoveralls`, `coveralls.json` (minimum 100), `mix test --cover` →
  `mix coveralls` in CI and `precommit`.
- Fill gaps: Mix tasks (stubbed HTTP), Oban workers, EvalCategoryLive,
  EvalQueueLive, Router/Gemini/Scripts, Library, Evals, PageRouter …

### P9. Security review (report only)
- Independent review of the integrated branch: auth/session, OAuth
  callback, admin gating of every event and route, worker token handling,
  SSRF via manifest/collection URLs, IIIF fetch limits, CSP and isolation
  headers, upload/download endpoints, rate limiting, secrets in config and
  image, dependency audit. Findings reported to the user; **no fixes**.

## Agents

- P1 by one agent (cross-cutting; it must finish before the rest merge).
- Then P2, P3, P4, P5, P7 as parallel agents in worktrees off the P1
  result; P6 after P2; P8 after merging; P9 as a fresh agent with no
  context but the code.
- Agents never push; they commit only on their own local worktree branch
  (approved), and I merge into `collaborative-ocr` and run the full suite.

## Things only you can do

- Create a Google OAuth client (Web app), redirect URI
  `https://<host>/auth/google/callback` (+ `http://localhost:4000/...`),
  and set `GOOGLE_CLIENT_ID` / `GOOGLE_CLIENT_SECRET`.
- Create the GitHub repo and push; enable GHCR packages.
- `fly launch` / Postgres attach / secrets, when you want it live.
