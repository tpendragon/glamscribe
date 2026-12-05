# browser_worker

The in-browser volunteer worker. `/contribute` embeds it; Phoenix serves it at
`/volunteer/` (`/volunteer/index.html` is the bare page).

## Production files

Only these are served (`GlamScribeWeb.Endpoint.browser_worker_files/0`) and
shipped in the image (the Dockerfile copies `browser_worker/*.js` and
`index.html`, plus `node_modules/` from `package.json`):

| file | what |
|---|---|
| `index.html` | bare worker page |
| `worker.js` | the lease / read / submit loop against the coordinator API |
| `ocr.js` | transformers.js runner; `MODELS` lists the routable browser pipelines only (`GlamScribe.Models.browser_pipelines/0`) |
| `nemotron.js` | onnxruntime-web runner for Nemotron Parse |
| `router.js`, `script.js` | page classifier and script model (sorting pages) |
| `layout.js` | PP-DocLayoutV3 layout |

Changing a routable model's entry in `ocr.js` changes what volunteers run.

Unit tests for the worker's pure helpers (no browser):
`node --test browser_worker/test/*.test.mjs`.

Also here: `results/` (bench output; `GlamScribe.RoutingPolicy.browser_benches/0`
and `mix ocr.evals.import_browser` read it, so it stays at this path),
`FINDINGS.md` (lab notebook), `model_cards/`, `nemotron_export.py` and
`publish_hf.sh` (building and publishing our ONNX exports), `models/`
(gitignored local copies of model files).

## From a terminal (`cli.sh`, `cli.mjs`; experimental)

For volunteers who'd rather not keep a tab open: the same worker as
/contribute, run in Chromium's new headless mode, which gets the real GPU
through WebGPU (Metal on a Mac; Vulkan on Linux, untested). It loads the
site's own `/volunteer/worker.js`, so it never drifts from what browsers run.

/contribute shows a line to copy, with the volunteer's ticked models and token
(`GlamScribeWeb.VolunteerCommand`):

    curl -fsSL https://glamscribe.com/volunteer/cli.sh | sh -s -- --token <token> --models lighton-1b,kraken

`cli.sh` keeps everything in `~/glamscribe-volunteer`: Node.js from
nodejs.org (checksum verified) only if the machine has no Node 18+, the
pinned Playwright and its Chromium, the browser profile with the models, and
`cli.mjs`, fetched fresh each run. Delete the folder to remove it all.

`cli.mjs` prints a line per event, with download progress for the
transformers.js models and a running tally of pages read and sorted (and a
summary on Ctrl-C). A browser crash, or the browser growing past
`--max-rss-mb` (default 20000; RSS, or on a Mac `top`'s footprint, which
counts the GPU process's WebGPU memory that RSS misses), starts a fresh one after 15 s doubling to 5
minutes; only a refused token stops it (exit 1). `--help` lists the options;
the token can also come from `GLAMSCRIBE_TOKEN_FILE` or `GLAMSCRIBE_TOKEN`.

## Benches (`bench/`)

Not served by Phoenix and not shipped. Each bench is a Playwright script
that opens a page in Chromium (new headless, real GPU) served by
`bench/serve.mjs`, which serves the repo root (so `/browser_worker/...`,
`/browser_worker/models/...`, `/evals/images/...` and the model routes
resolve) with COOP/COEP headers and a stub coordinator under `/stub/`.
Results go to `browser_worker/results/` whatever the working directory.

| script | page | measures |
|---|---|---|
| `bench_ocr.mjs` | `bench_ocr.html` | VLM OCR on eval pages, with RSS sampling |
| `bench_router.mjs`, `compare_router.mjs` | `router.html` | page classifier vs Elixir |
| `bench_script.mjs` | `script.html` | script model vs Python |
| `bench_layout.mjs`, `score_layout.mjs`, `layout_elixir.exs` | `layout.html` | layout vs Ortex |
| `e2e.mjs` / `e2e_phoenix.mjs` | `index.html` | the worker against the stub / a real coordinator |

`bench/models.js` holds bench-only models (GLM-OCR, Qwen3.5 0.8B, the
LightOnOCR-3 0.8B variants, LightOnOCR-2 1B); `bench_ocr.html` merges them
into `MODELS`.

The eval page images (`evals/images/ID.jpg`, 2000 px) aren't in git;
`mix ocr.evals.fetch_images` downloads them from IIIF. To run a model over
every eval page, a few pages per fresh browser: `bench/bench_all.sh` (and
`docs/EVALS.md` for the whole procedure).

```sh
(cd browser_worker && npm install && npx playwright install chromium)
mix ocr.evals.fetch_images                        # evals/images/ from IIIF
node browser_worker/bench/serve.mjs 8777 &        # NO_LOCAL_MODELS=1: fetch our builds from the Hub
# <port> <device> <dtype> <maxSide> <pages> [model]
MAX_RSS_MB=20000 node browser_worker/bench/bench_ocr.mjs 8777 webgpu q4 1540 \
  en_print__df64d289_017,ru_print__acc0fabb_005 tpendragon/LightOnOCR-3-1B-ONNX
mix ocr.evals.import_browser --pipeline browser-lighton3-1b --read page:1540 \
  browser_worker/results/ocr_LightOnOCR-3-1B-ONNX_webgpu_q4_1540.json
```

**Always keep the `MAX_RSS_MB` guard** (default 20000): the bench kills the
browser when its total RSS passes it, so a runaway model can't take the
machine down. Check for leftover llama-server / mlx servers before a long run.
Other `bench_ocr.mjs` env vars: `REGIONS=1` (layout, then each region;
`CROP_MAX`, `CROP_PIXELS`, `PAGE_MAX`), `MAX_NEW`, `MAX_PIXELS`,
`BUFFER_CACHE`, `TAG` (suffix for the result file), `TIMEOUT`, `HEADED`.
