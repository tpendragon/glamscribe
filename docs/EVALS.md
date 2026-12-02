# Evals: re-running them

The evals decide which model reads which kind of page (the routing table,
`GlamScribe.RoutingPolicy`). Everything needed to check or redo that is in
this repository, apart from the page images and the model weights, which are
downloaded. There are three levels:

1. **Reproduce the routing table from the recorded runs** (minutes): load
   `evals/runs/*.json` into a database and look at the proposals.
2. **Re-run the native models** (about 10 hours on an M-series Mac for all of
   them, unattended): each one is run against the eval pages, one model in
   memory at a time.
3. **Re-run the browser models** (hours per model): the same pages in
   headless Chromium on WebGPU, the way volunteers' browsers run them.

## What's in the eval set

| path | what |
|---|---|
| `evals/pages*.json` | the eval pages: id, category, IIIF image service, catalog record. Categories are prefixed by language/script (`en_print`, `he_print`, `med_latin`, `zh_toc`, …) |
| `evals/ground_truth/<id>.md` | hand transcriptions (reading order). `[?]` marks illegible text (ignored by the metric); `⟦…⟧` optional text (scored with and without, the better counts). Some pages also have `.diplomatic.md` (unexpanded abbreviations) and `.table.json` (table cells) |
| `evals/runs/*.json` | one record per finished run: pipeline, config, notes and per-page scores |
| `browser_worker/results/*.json` | raw browser bench output (text per page), which `mix ocr.evals.import_browser` scores |
| `evals/images/` | the page images at 2000 px. **Not in git**: see below |

**Page images** belong to the holding institutions, which serve them through
their IIIF image services. So they aren't redistributed here (or in a dataset);
`mix ocr.evals.fetch_images` downloads them from the IIIF URLs in
`evals/pages*.json`. The native evals fetch each page from IIIF as they go;
only the browser benches and three tests need the local copies.

**Metrics** (`GlamScribe.Metrics`): CER and WER (order-sensitive), bag-of-words
F1 (order-insensitive: high F1 with high CER points to a reading-order
problem), and `cer_w`, CER weighted by characters across pages. The routing
compares `cer_w`.

**Cells.** The router sorts pages into kinds ("Hebrew print", "Chinese
table", …: `RoutingPolicy.cells/0`), and each kind takes its evidence from
some eval categories. For every kind, the candidates measured on all its
pages are ranked by `cer_w`. Browser reads are preferred where they're close:

- *accurate*: the most accurate candidate, unless a browser read is within
  0.005 of it (within 0.01 for the browser build of that same model, e.g.
  Chandra 2 in a browser for native Chandra 2);
- *volunteers*: of the browser reads within 0.01 of the most accurate (0.02
  for the same model's browser build), the one most volunteers can run;
  native only when no browser read is close.

Proposals are flagged where the evidence is thin (under 3 pages, one page
with most of the text) or the call is close.

## Setup

```sh
# Elixir/Erlang (asdf, .tool-versions); uv and Rust (devbox, devbox.json)
lando start                    # Postgres (dev :5440, test :5441), or point DATABASE_* at your own
devbox run -- mix setup        # deps (compiles the Ortex NIF), database, assets
mix ocr.fetch_models page-models   # page router, script and layout ONNX (216 MB, sha256-pinned)
```

## 1. Reproduce the routing table

```sh
mix ocr.evals.load_runs        # evals/runs/*.json -> the database (skips ones already loaded)
mix ocr.routing                # proposals that differ from the approved table, with flags
mix phx.server                 # then /evals (scores) and /evals/routing (proposals, ranked candidates)
```

## Publishing to production

Production doesn't get every run ever made. `mix ocr.evals.publish` folds
`evals/runs/` into `evals/published/`: per model and read setting, its newest
result on every page (some runs cover a few categories, so it merges them;
runs marked INVALID are left out), which is exactly the evidence the routing
reads. Commit `evals/published/` (and `priv/routing/approved.json`) and
deploy: the migrate step loads it, replacing changed records and dropping
withdrawn ones (`GlamScribe.Release.load_evals/0`).

```sh
mix ocr.evals.publish          # after new runs or `mix ocr.evals.import_browser`
git add evals/published evals/runs && git commit && fly deploy
```

The approved table is `priv/routing/approved.json`. Approving
(`mix ocr.routing approve CELL…` or on `/evals/routing`) records it in the
database; `mix ocr.routing export` writes the choices back to that file for
review in git.

## 2. Re-run the native models

```sh
devbox run -- native/run_evals.sh                       # every native model the routing weighs
devbox run -- native/run_evals.sh tesseract ovis        # some
EVAL_ONLY=en_pamphlet devbox run -- native/run_evals.sh tesseract   # a quick check (4 pages)
```

For each pipeline the script starts its server, runs
`mix ocr.eval PIPELINE` (layout runs in-process), stops the server and logs
to `tmp/evals/`. Each run lands in the database and as a new
`evals/runs/*.json`. The newest run of a pipeline wins for the pages it
covers, so `mix ocr.routing` then reflects it.

| pipeline | server (port) | needs | measured time (310 pages, M1 Ultra) |
|---|---|---|---|
| `tesseract` | `native/classic_server` (8771) | Tesseract 5.5.2 with all languages (devbox provides it) | 0.3 h |
| `nemotron-page` | mlx-vlm (8083) | downloads `geoHeil/Nemotron-3.5-Parse-MLX-bf16` | 0.5 h |
| `ovis` | mlx-vlm (8084) | a local MLX conversion (`native/vlm_server/README.md`, OvisOCR3) | 0.7 h |
| `lighton4b-gguf-q8` | llama-server (8090) | `brew install llama.cpp`; weights fetched (5 GB) | 1.1 h |
| `chandra-page-gguf-q8` | llama-server (8090) | weights fetched (6 GB) | 1.8 h |
| `qwen35-4b-gguf>chandra-gguf` | llama-server (8090) | weights fetched (11 GB) | 2.6 h |
| `genizah-v21b` | mlx-vlm (8085) | a merged + converted LoRA (`native/vlm_server/README.md`, Cairo Genizah); Hebrew pages only | 3.2 h (44 pages) |

The MLX servers need Apple Silicon. llama-server runs anywhere llama.cpp
does; the GGUF pipelines are the ones command-line volunteers run.
Other pipelines in `lib/glam_scribe/models.ex` run the same way: start the
server their entry names and run `mix ocr.eval PIPELINE [--only en_,ru_]`.

## 3. Re-run the browser models

```sh
(cd browser_worker && npm install && npx playwright install chromium)
mix ocr.evals.fetch_images                     # evals/images/ from IIIF
node browser_worker/bench/serve.mjs 8777 &     # serves the repo + a stub coordinator
browser_worker/bench/bench_all.sh tpendragon/kraken-ppocrv6-medium-ONNX fp32 2000 all 25
```

`bench_all.sh` runs the model over every eval page, a few pages per fresh
browser (memory grows per page); `MAX_RSS_MB` (default 20000) kills a
browser that outgrows it. The read settings the routes use are in
`RoutingPolicy.browser_benches/0`, which lists the result files behind
each browser candidate; add new result files there, then

```sh
mix ocr.evals.import_browser --all             # score the bench output, as eval runs
mix ocr.routing
```

The browser models and their settings:

| pipeline | model (Hugging Face) | dtype | page size | env |
|---|---|---|---|---|
| `browser-kraken-ppocr` | `tpendragon/kraken-ppocrv6-medium-ONNX` | fp32 | 2000 | |
| `browser-lighton3-1b` | `tpendragon/LightOnOCR-3-1B-ONNX` | q4 | 1024 or 1540 | `MAX_NEW=8192` for dense pages |
| `browser-lighton3-4b` | `tpendragon/LightOnOCR-3-4B-ONNX` | q4 | 1024 | |
| `browser-nemotron` | `tpendragon/Nemotron-3.5-Parse-ONNX` | q4_0 | 2048 | |
| `browser-chandra2` | `tpendragon/chandra-ocr-2-ONNX` | q4 | 2000 | `MAX_PIXELS=2600000 MAX_NEW=8192`, 1 page per browser |

More on the benches (other scripts, every env var): `browser_worker/README.md`.

## Adding to the evals

- **A page**: add it to an `evals/pages*.json` with its IIIF image service
  and catalog record, transcribe it to `evals/ground_truth/<id>.md`, then
  run the models on it (`--only` its category).
- **A model**: add a pipeline to `lib/glam_scribe/models.ex` (native) or a
  runner to `browser_worker/` (browser), run it on all pages, and for it to
  compete in routing, list it in `RoutingPolicy.measured_by/0` or
  `browser_benches/0`.
