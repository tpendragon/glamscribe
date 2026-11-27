# OCR Runner

Bulk OCR + layout segmentation for IIIF items from
[Princeton Digital Collections](https://digital-collections.princeton.edu)
(Figgy manifests). Interface and orchestration are Elixir/Phoenix; models run
behind HTTP services so the same code drives local Apple-Silicon dev and
container / GPU deployments.

## Routing (default `auto`)

Each page's 512 px thumbnail goes to a tiny ONNX classifier (model_server `/route`,
~30 ms): material, layout, has-text, orientation (+ a weak script guess; catalog
language wins). `OcrRunner.PageRouter` maps that to a pipeline:
`auto` = fastest near-best per page type, `auto-accurate` = Chandra-2 whole page
where it is best. Text-free pages get layout only (`none`); upside-down pages are
rotated via IIIF. Eval: auto 0.120 cer_w @14 s/page, auto-accurate 0.084 @23 s/page
(best single local model 0.104).

## How a page is processed

```
IIIF manifest ─► pages ─► Oban job per page
  1. layout     PP-DocLayoutV3 (model_server, :8765) on a 2000px rendition
                → block regions (text/title/caption/image/table/…) + reading order
  2. dedupe     drop container boxes / duplicates (OcrRunner.Regions)
  3. recognize  each text region cropped at full res from the IIIF image server,
                sent to tier 1; OcrRunner.Quality flags (loop, truncation, wrong
                script, sparse output, low token confidence) escalate the region
                to the next tier
  4. assemble   region texts in reading order → page text; regions keep bboxes
```

Pipelines (ordered tiers) and models are defined in `lib/ocr_runner/models.ex`.
Any model is reachable through either Ollama's API or an OpenAI-compatible
`/v1/chat/completions` endpoint (mlx_vlm.server locally; vLLM / Cloud Run in
production — override `url:` per model via `config :ocr_runner, :models`).

## Simple setup (GGUF + llama.cpp)

The goal is that everything runs from **one Elixir app + one `llama-server`
binary**, with no Python services. Status (see `docs/PORTABILITY.md`):

| piece | runs as | status |
|---|---|---|
| page router (which model per page) | ONNX in Elixir via Ortex (`OcrRunner.RouterModel`) | done; matches the Python service on 50/50 eval pages |
| Chandra 2, LightOnOCR-3-4B, OvisOCR3, Qwen3.5-4B | GGUF via `llama-server` (`llama/models.ini`) | done; equal or better than MLX (Chandra Q8 0.083 vs 0.095 cer_w; Q4_K_M 0.084 at 3.1 GB, the recommended volunteer size) |
| GLM-OCR; full auto-accurate stack | GGUF via `llama-server` + ONNX router/layout | done; GLM 0.271 vs 0.260 MLX at 3x speed; `OCR_RUNTIME=gguf OCR_LAYOUT_BACKEND=ortex` auto-accurate 0.075 vs native 0.073 (only Genizah still on MLX) |
| layout detection (PP-DocLayoutV3) | ONNX in Elixir via Ortex (`OcrRunner.LayoutModel`) | done; 426/426 regions match the Python service on 50 eval pages (≤8 px drift), ~0.8 s/page on CPU vs 0.26 s on MPS. The 134 MB ONNX is generated once by `model_server/scripts/export_layout_onnx.py` (not hosted yet); `layout_backend: :http` keeps the Python service |
| Genizah Qwen3-VL fine-tune, Tesseract, Nemotron | still mlx-vlm / Python | Genizah needs our own GGUF conversion (LoRA touches the vision tower); Nemotron has no llama.cpp support |

```sh
brew install llama.cpp                 # or: devbox add llama-cpp
mix ocr.fetch_models chandra2-q4       # sha256-verified download into gguf/ (3.1 GB)
llama-server --models-preset llama/models.ini --port 8090   # serves every preset
mix ocr.eval chandra-page-gguf-q4 --only en
```

## Distributed processing (volunteers)

A coordinator offers pages; authorized workers lease them, OCR locally and
post results with provenance (`OcrRunner.Volunteer`). Anyone can read
finished pages as JSON Lines (dataset format `ocr_runner.page/1`).
How it could grow from here (phases, trust model, decisions): `docs/COLLABORATIVE.md`.

**The coordinator runs no models.** It hosts model files (`/models/router/*`,
`/models/layout/*`, browser models under `/volunteer/models/*`), hands out
work, and keeps results. Volunteers:

1. **sort pages** ("route" tasks): run the 10 MB page picker and send the
   classification; the coordinator applies the routing table (a lookup) and
   stores one pipeline per page: the most accurate model, or LightOn 1B in a
   browser for English print, where evals show it's within 0.01 CER;
2. **read pages** ("ocr" tasks) routed to a pipeline they host, never a
   stand-in. Pages whose model nobody online hosts wait, and `/contribute`
   shows them as "nobody running it".

   Both kinds of worker also run layout detection (PP-DocLayoutV3; in the
   browser via onnxruntime-web, ~1.3 s a page) and send regions with the text.

**Prototype: `/contribute`.** Live totals, the waiting queue per model, an
activity feed, a leaderboard with hidden-test accuracy, and a one-click
in-browser worker. The volunteer picks which browser models they're willing
to run; the browser always helps sort, and downloads a reading model only
while pages are waiting for it. Self-registration is open in dev
(`OCR_VOLUNTEER_REGISTRATION=open|closed`).

**Everything goes to volunteers by default.** Items ingested from the Library
page or `mix ocr.ingest`, and re-runs from an item page, are offered at
`/contribute`: browsers and command-line volunteers (`mix ocr.volunteer`)
sort and read them. An item with a hand-picked pipeline skips sorting and
waits for a volunteer hosting that pipeline. `OCR_PROCESS_WITH=local` opts
back into Oban jobs for our own `bin/worker` node.

```sh
mix ocr.ingest <figgy-id> [--pages 0-9] [--replication 2]
```

```sh
# command-line worker: sorts pages and reads those routed to models it hosts
# (with OCR_RUNTIME=gguf: the pipelines whose GGUF weights are downloaded)
OCR_RUNTIME=gguf mix ocr.volunteer --server https://coordinator.example --token $TOKEN [--once]
# public results
curl https://coordinator.example/api/v1/items/<item_id>/pages.jsonl
```

Browser worker (`browser_worker/`): in dev, Phoenix serves it at
`/volunteer/` (used by `/contribute`; `/volunteer/index.html` is the bare
version). It sorts pages with the router ONNX, and reads the pages routed to
LightOnOCR-3 1B (our q4 browser build, `model_server/scripts/export_lighton3_onnx.py`, preset `1b`)
on WebGPU (transformers.js), with PP-DocLayoutV3 layout, then posts the results. Configured collaborator tokens:
`OCR_VOLUNTEER_TOKENS="<token>:<name>"` (and `OCR_VOLUNTEER_GOLD_RATE=0.1` to
mix in hidden gold pages from `OcrRunner.Volunteer.import_gold/0`; per-worker
accuracy: `OcrRunner.Volunteer.worker_stats/0`). Model files: see
`browser_worker/FINDINGS.md`.

With `replication: 2`, two workers OCR the same page; if their texts differ
by more than 5% CER the page is marked `disputed` for a trusted re-run.

## Services

| service | what | start |
|---|---|---|
| Phoenix app | UI :4000 + Oban worker node | `bin/web` + `bin/worker` (or `OCR_ROLE=all mix phx.server`) |
| layout | PP-DocLayoutV3 (transformers, MPS) :8765 | `devbox run -- model_server/run.sh` |
| Ollama | GLM-OCR, Qwen 3.5 / 3.8 | `ollama serve` (system) |
| mlx-vlm | Chandra OCR 2 (8-bit MLX) :8080 | `devbox run -- vlm_server/run.sh` |
| kotenocr | NDL classical-Japanese OCR :8770 | see `kotenocr_server/README.md` |

Elixir/Erlang via asdf (`.tool-versions`: OTP 27.3.4.16 — devbox's OTP 27.2
fails TLS to hex.pm); Python services and the Rust toolchain via devbox
(`devbox.json`: uv, rustc/cargo 1.98 — needed to compile Ortex, the ONNX NIF).
Run `mix` inside `devbox shell` (or `devbox run -- mix ...`) the first time you
compile, or whenever deps change.

## Usage

With `OCR_PROCESS_WITH=local` (not the default; see the volunteer section),
pages become Oban jobs for a worker node.
Only a node started with `OCR_ROLE=worker` (or `all`) runs jobs, so plain
`mix run` / `mix ocr.*` commands never grab queued jobs.
Single node: `OCR_ROLE=all mix phx.server`.
Two nodes (recommended while developing — code reloads can't kill jobs):

```sh
bin/worker   # Oban queues (pages, items, evals), own build dir, no HTTP
bin/web      # UI on :4000, only enqueues jobs
```

Eval jobs carry Oban priorities (0 = first); slow pipelines (Chandra) can be
queued at priority 9 so fast comparisons finish first. Progress: `/evals/queue`.

```sh
mix ecto.migrate
bin/web                                         # http://localhost:4000
mix ocr.ingest <figgy-uuid | item URL | manifest URL> [--pipeline glm] [--pages 0-9]
mix ocr.eval <pipeline> [--only en,ru] [--no-layout] [--notes "..."]
```

UI: `/` library + ingest, `/items/:id` book viewer (region overlays, per-region
model/tier/flags, full text, `.txt` download), `/evals` dashboard,
`/evals/runs/:id`, `/evals/pages/:key` (ground truth vs output diff).

## Evals

`evals/pages.json` lists the eval pages; `evals/ground_truth/*.md` are hand
transcriptions (diplomatic, reading order; see `*.notes.txt`). Each run is
stored in the DB and as `evals/runs/<ts>_<id>_<pipeline>.json`.
Ground-truth markup: `[?]` = uncertain/illegible (ignored by the metric);
`⟦…⟧` = optional text (e.g. legible but struck/cancelled) — outputs are scored
with and without it and the better variant counts.
Metrics (`OcrRunner.Metrics`): CER/WER (order-sensitive), bag-of-words F1
(order-insensitive — high F1 + high CER ⇒ reading-order problem), and
`cer_w` (character-weighted CER across pages, the headline number).
See `docs/FINDINGS.md` for results and decisions.
