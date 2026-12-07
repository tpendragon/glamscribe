# Browser worker feasibility spike: findings

A dated lab notebook: file names below are as they were at the time (bench scripts now
live in `bench/`, see `README.md`).

Measured 2026-11-26 on an Apple M1 Ultra (20 cores, 128 GB unified memory), macOS 26.
**Timings are noisy.** Ollama and llama-server were running eval jobs on the same GPU for
most of the session. The same GLM page took 25.9 s in the benchmark and 15.8 s later in the
end-to-end run, so treat the OCR speeds as rough figures (±50%).

| thing | version |
|---|---|
| Browser | Chromium 159.0.0.0 from Playwright 1.65.1 (`chromium-1255`), launched with `channel: "chromium"` (new headless) |
| Router runtime | onnxruntime-web 1.31.1 (`dist/ort.all.min.mjs`) |
| VLM runtime | @huggingface/transformers 4.3.2 (`dist/transformers.js`), which bundles onnxruntime-web 1.31.0-dev.20260914-8d85527a0 |
| Node | 24.22.3 (static server and Playwright drivers only) |

Firefox and WebKit were **not tested**. The cached builds (firefox-1538, webkit-2336) don't
match Playwright 1.65.1, which wants firefox-1572 and webkit-2388, and I didn't download new ones.

## TL;DR

| question | answer |
|---|---|
| Router in browser? | **Yes, exact.** 50/50 pages make identical decisions to Elixir. 25 ms/page (WebGPU) or 32 ms/page (WASM), vs 35 ms in Ortex. Requires `imageSmoothingQuality="high"`. |
| GLM-OCR in browser (WebGPU q4f16)? | **Yes.** Mean CER 0.064 on 5 English pages (as good as Ollama GLM whole page). 16–61 s/page, 653 MB download, ~3.2 GB RSS. |
| GLM-OCR on CPU (WASM)? | **Barely.** 160 s for one page (2 tok/s). The next page crashed (integer overflow in the vision encoder). The stock q4 embed graph can't load on WASM at all. |
| LightOnOCR-2-1B? | q4f16 **broken** (outputs `!!!!…`). **q4 works and is the best result:** mean CER 0.028, 18–32 s/page, but 7 GB RSS. |
| Input size | Keep the longest side ≤ ~1024 px. At 1600 px the WebGPU device was lost on the 2nd page. |
| End-to-end page | **Works against a stub.** Lease → IIIF fetch → OCR → submit, 2 pages, HTTP 201 each, CER identical to the benchmark. |

## 1. Router (`router_uint8.onnx`) in the browser

All 50 `evals/images/*.jpg` (1300–2000 px originals). The browser does the letterbox to 512
on an `OffscreenCanvas`: white fill, `drawImage` at
`round(w·512/max)` × `round(h·512/max)`, floor offsets, RGBA→RGB `uint8` `[1,512,512,3]`. The
Elixir reference is `GlamScribe.RouterModel.classify/1` → `results/router_elixir.json`
(median 34.7 ms/page including the stb resize). Agreement means all of scripts, material,
layout, has_text and rotate match.

| config | decisions identical | mean / max abs prob drift | ms/page median (preprocess + infer) | 1st page | session create |
|---|---|---|---|---|---|
| WASM EP, smoothing `high` | **50/50** | 0.0048 / 0.147 | 31.8 (6.1 + 24.7) | 89 ms | 454 ms |
| WebGPU EP (Metal), smoothing `high` | **50/50** | 0.0048 / 0.147 | **25.1** (5.5 + 19.4) | 996 ms | 540 ms |
| WASM EP, smoothing `low` (canvas default) | 43/50 | 0.016 / 0.512 | 30.0 (2.5 + 27.3) | 89 ms | 485 ms |
| WebGPU in headless *shell* (SwiftShader) | 50/50 | 0.0048 / 0.147 | 758 | 15.5 s | 683 ms |

* Largest drift: `en_print__df64d289_008` orientation p(0°) is 0.875 in Elixir and 0.728 in
  the browser. Both are below the 0.9 rotate threshold, so the decision is unchanged.
  Top-1 material/layout drift is ≤ 0.13 (`visual__c3e5b123_000`).
* With the default `low` smoothing, 7 decisions change, including
  `he_print__4a88cd39_000`: latin+hebrew → latin, plus rotate 180°. The others: ja_woodblock
  +han, ru_print cyrillic→latin, table_es +devanagari, 2 material flips, 1 layout flip.
  **Always set `ctx.imageSmoothingQuality = "high"`** (`router.js`).
* WebGPU and WASM give identical probabilities (fp32 graph). The only difference from Elixir
  is the canvas resize vs stb_image_resize.
* **Headless WebGPU:** Playwright's default `chromium-headless-shell` exposes only a
  SwiftShader fallback adapter (`isFallbackAdapter: true`, no shader-f16).
  `channel: "chromium"` (new headless) gets the real `apple / metal-3` adapter with
  `shader-f16` and `maxBufferSize` 4 GiB. Only `--enable-unsafe-webgpu` was passed; no Vulkan
  or Metal flags were needed. Headed Chromium sees the same adapter (`probe_gpu.mjs`).

## 2. OCR VLMs in the browser

Pages: `en_print__df64d289_008/_017`, `en_typescript__e7b4db01_001/_002`,
`en_pamphlet__0a443cd0_020`. Each page is downscaled in the browser so its longest side is
1024 px (→ 648–798 × 1024) and OCRed as a whole page, with greedy decoding and at most 2048
new tokens. CER uses **`GlamScribe.Metrics.score/2`**, the eval metric, via `score.exs`.
"First token" is the time to the first generated token (vision encoder + prefill). Peak RSS is
summed over all browser processes (browser + renderer + GPU) with `ps` every 500 ms; on Apple
unified memory it includes GPU allocations only partly.

### Sizes and load

| model / dtype | download (onnx + data) | load from local disk | peak RSS |
|---|---|---|---|
| GLM-OCR q4f16 | **653 MB** (+5.4 MB tokenizer) | 3.9–5.9 s | **3.15–3.23 GB** |
| GLM-OCR q4 (WASM) | 737 MB (q4 embed can't load on WASM, see below) | — | — |
| GLM-OCR WASM working mix (fp32 embed + q4 vision/decoder) | 1043 MB | 4.3 s | 5.6 GB |
| LightOnOCR-2-1B q4f16 | 677 MB | 3.1 s | 5.8 GB (but broken output) |
| LightOnOCR-2-1B q4 | 755 MB | 3.4 s | **7.0 GB** |

HF CDN download speed here was ~47 MB/s (1.4 GB in 30 s with curl), so a first download takes
roughly 15 s to several minutes, depending on the volunteer's connection.

### GLM-OCR (`onnx-community/GLM-OCR-ONNX`), WebGPU, q4f16, 1024 px, prompt `Text Recognition:`

| page | CER browser | Ollama GLM whole page (run 1) | Ollama GLM + layout (run 86) | s/page | first token | new tok | tok/s |
|---|---|---|---|---|---|---|---|
| en_print_008 | **0.0008** | 0.0106 | 0.0008 | 47.5 | 6.7 s | 329 | 8.1 |
| en_print_017 | **0.116** | 0.176 | 0.112 | 25.9 (15.8 in e2e) | 4.1 s | 213 | 9.9 (18.6 in e2e) |
| en_typescript_001 | **0.125** | 0.150 | 0.064 | 61.4 | 21.2 s | 403 | 10.1 |
| en_typescript_002 | **0.062** | 0.060 | 0.025 | 40.1 (20.7 in e2e) | 13.3 s | 458 | 17.2 |
| en_pamphlet_020 | **0.018** | — | — | 31.5 | 6.1 s | 502 | 20.0 |
| **mean** | **0.064** | | | **41** | | | |

* Quality is equal to or better than Ollama's GLM-OCR on whole pages, so the q4f16 export
  isn't costing accuracy here. Layout + region OCR (run 86) is still better on typescript.
* There are 860–1090 prompt tokens, mostly image tokens. Image preprocessing takes 0.2–0.4 s.
* **Half-page crops** (each half downscaled to 1024 wide, texts joined; `_crops.json`):
  en_typescript_001 gave CER **0.116** (whole page 0.125) in 30.9 s total (12.9 + 18.0 s);
  en_print_017 gave 0.116 (same as whole page) in 23.2 s (10.9 + 12.3 s). First token per
  crop was 3.6–5.6 s at 14–24 tok/s. Crops cost no more time than whole pages and keep the
  vision encoder small, so region mode in the browser is fine.
* **1600 px** (the protocol's `!1600,1600`; `_1600.json`): en_print_017 (1077×1600) took
  50.3 s, with the first token at **31.9 s** (the vision encoder dominates). Then
  en_typescript_001 (1247×1600) **failed**:
  `Failed to execute 'mapAsync' on 'GPUBuffer': Device was lost before MapAsync completed`
  (ORT `webgpu/buffer_manager.cc:643`, in `decoder_forward`), with peak RSS 4.9 GB. GLM's
  vision encoder uses full attention over all patches, so cost grows with the square of the
  pixel count. **Cap at ~1024 px or crop.**

### GLM-OCR on WASM (CPU), 1024 px

| attempt | result |
|---|---|
| dtype `q4` (all modules) | **Fails to load:** `Could not find an implementation for GatherBlockQuantized(1) node with name '/model/embed_tokens/Gather_Quant'`. The WASM EP lacks this op. |
| embed `quantized` (int8) + q4 | Same error: the int8 embed graph also uses `GatherBlockQuantized`. |
| embed **fp32** (365 MB) + vision/decoder q4 | en_print_017: **160 s**, first token at **52.5 s**, **2.0 tok/s**, CER 0.116 (same text as WebGPU), RSS 5.6 GB. Then en_typescript_001 (798×1024) **crashed** in the vision encoder: `SafeIntExceptionHandler … SafeIntOnOverflow() Integer overflow` (probably a >4 GB attention buffer on the 32-bit wasm heap). |

So a WASM fallback for GLM-OCR isn't practical: it is ~10× slower than WebGPU and fails on
larger inputs. It might work with small region crops (unverified).

### LightOnOCR-2-1B (`onnx-community/LightOnOCR-2-1B-ONNX`), WebGPU, 1024 px, no text prompt

| dtype | result |
|---|---|
| q4f16 | **Broken:** every page produced 2048 × `!` (token 0), the signature of an fp16 overflow/NaN. It ran 86–115 s/page at ~20 tok/s before hitting the token cap. |
| **q4** | Works: |

| page | CER (q4) | s/page | first token | new tok | tok/s |
|---|---|---|---|---|---|
| en_print_008 | **0.000** | 20.8 | 5.4 s | 302 | 19.7 |
| en_print_017 | **0.061** | 18.2 | 6.4 s | 227 | 19.1 |
| en_typescript_001 | **0.037** | 29.4 | 7.6 s | 413 | 18.9 |
| en_typescript_002 | **0.035** | 30.3 | 6.3 s | 444 | 18.5 |
| en_pamphlet_020 | **0.006** | 31.8 | 5.8 s | 488 | 18.8 |
| **mean** | **0.028** | **26** | | | |

LightOnOCR-2-1B q4 beats GLM q4f16 on all 5 pages (mean CER 0.028 vs 0.064) and is faster
(26 vs 41 s/page, though noisy). The catch is memory: fp32 activations push peak RSS to ~7 GB,
so it needs a high-end machine. Pixtral's processor also caps the image at 1540 px internally.

## 3. End-to-end worker page

`index.html` (form + log) starts `worker.js` as a module Web Worker. The worker:

1. loads GLM-OCR q4f16 on WebGPU (`ocr.js`);
2. `POST {coordinator}/api/v1/leases` with `Authorization: Bearer …`;
3. fetches `{image_service}/full/!1600,1600/0/default.jpg` and downscales it to 1024;
4. OCRs it and `POST {coordinator}/api/v1/leases/:page_id` with
   `{text, regions: [], pipeline: "browser-glm", provenance: {runtime: "transformers.js@4.3.2", model, device, dtype, elapsed_ms, image_size, new_tokens, user_agent}}`;
5. repeats until it gets a 204.

I tested it against `stub.mjs`, a fake of `WorkController` plus a fake IIIF service, with 2
pages (`e2e.mjs`):

| page | lease | OCR | submit | CER |
|---|---|---|---|---|
| en_print_017 | 200 | 15.8 s, 213 tok | **201** `{"id":1,"status":"accepted"}` | 0.116 |
| en_typescript_002 | 200 | 20.7 s, 458 tok | **201** | 0.062 |

The model loaded in 2.2 s (local files). A bad token gets `401 unauthorized` from the stub.
The stub ignores the IIIF size and serves the 2000 px original; the worker downscales it.

To run it by hand: `STUB_PAGES=en_print__df64d289_017 node browser_worker/serve.mjs 8642`,
then open `http://127.0.0.1:8642/browser_worker/index.html`.

**Not tested against Phoenix.** Pointing it at the real app needs one of:
* serving `browser_worker/` from Phoenix (same origin: the simplest option), or
* CORS on `/api/v1/leases*`, which the router has none of today.

IIIF image servers must also send `Access-Control-Allow-Origin`. And because anonymous
browsers can't be trusted, offer pages with `replication ≥ 2` so `Volunteer.settle/1`
cross-checks them.

## Gotchas (each cost debugging time; fixes are in `ocr.js`)

1. **GLM-OCR-ONNX config bug.** `config.json` → `transformers.js_config.use_external_data_format`
   lists only the fp32/fp16 graphs, so transformers.js never fetches `*_q4f16.onnx_data`.
   The error is `Deserialize tensor model_embed_tokens_weight_scales failed. Failed to load
   external data file "embed_tokens_q4f16.onnx_data", error: Module.MountedFiles is not
   available.` Fix: pass `use_external_data_format: 1` to `from_pretrained`. LightOnOCR's
   config is complete.
2. **transformers.js 4.3.2:** if `env.localModelPath` is a full `http://` URL, the local probe
   in `_get_file_metadata` is skipped, and you get `Cannot read properties of undefined
   (reading 'tokenizer_class')`. Use a path such as `/browser_worker/models/`.
3. `dist/transformers.web.js` has bare `onnxruntime-web` imports, so it doesn't load without
   an import map or bundler. Use the self-contained `dist/transformers.js`, and point
   `env.backends.onnx.wasm.wasmPaths` at the bundled ORT `.asyncify.{mjs,wasm}`; otherwise it
   pulls them from jsdelivr.
4. Processor argument order: Qwen-style (GLM) is `processor(text, image)`; Pixtral-style
   (LightOn) is `processor(image, text)`.
5. The `GatherBlockQuantized` op is missing on WASM (above).
6. The router needs smoothing `high`, and headless WebGPU needs `channel: "chromium"` (above).
7. The console showed `Unable to add response to browser cache: … 'put' on 'Cache':
   Unexpected internal error` for some model files (throwaway Playwright profile). It's not
   fatal, but check that model caching works in a real profile before relying on it.

## Verdict

* **Router:** ship it in the browser whenever useful: exact decisions, 10 MB, ~30 ms.
* **OCR:** a WebGPU browser worker is feasible for print/typescript pages on capable machines
  (Apple Silicon, recent discrete GPUs). Two options:
  * GLM-OCR q4f16: 0.65 GB, ~3 GB RAM, ~16–60 s/page, CER matches our server GLM.
  * LightOnOCR-2-1B q4: 0.75 GB, ~7 GB RAM, ~20–30 s/page, better CER.

  Cap inputs at ~1024 px or crop into regions. Expect roughly 100–200 pages/hour per capable
  volunteer. CPU/WASM-only machines are not useful volunteers for VLM OCR (≥160 s/page, and
  crashes). We have no numbers for laptop iGPUs, Windows, Firefox or Safari.

## Files

The bench and parity tooling has since moved to `bench/` (see `README.md`); `glm.html` is
now `bench/bench_ocr.html`. `score.exs`, `score_categories.exs` and `score_nemotron.exs` were
replaced by `mix ocr.evals.import_browser`, and `probe_gpu.mjs` was dropped once the answer
(use `channel: "chromium"`) was settled; they're in git history.

* Experiment 1: `router.js`, `bench/router.html`, `bench/bench_router.mjs`, `bench/compare_router.mjs`
  (`node browser_worker/bench/compare_router.mjs browser_worker/results/router_browser_*.json`)
* Experiment 2: `ocr.js`, `bench/bench_ocr.html`, `bench/bench_ocr.mjs`
* Experiment 3: `index.html`, `worker.js`, `bench/stub.mjs`, `bench/e2e.mjs`
* `bench/serve.mjs`: zero-dependency static server (COOP/COEP headers) with the stub under `/stub/`.
  Usage: `node browser_worker/bench/serve.mjs [port]`, default port 8642.
* `results/`: raw JSON for every run (failed runs are suffixed `_FAILED`; `*_probe*` runs used
  capped tokens). In `router_browser_chromium-shell_*` files, "shell" means headless-shell mode.
* `models/` (gitignored, 3.2 GB) and `node_modules/` (gitignored)

## LightOnOCR-2 1B as a real volunteer (2026-11-26, later)

Same 12 hidden gold pages, same coordinator, as the GLM-OCR run (`e2e_phoenix.mjs <token> <base>
onnx-community/LightOnOCR-2-1B-ONNX`, q4 on WebGPU, 1024 px):

| | GLM-OCR q4f16 | LightOnOCR-2 1B q4 |
|---|---|---|
| mean CER | 0.131 | **0.024** (0.097 before cleanup) |
| median CER | ~0.06 | 0.019 |
| pages better | 1 | 11 |
| s/page | 7–20 | 4.5–23 |

* The one bad LightOn page (es_poster, 0.87) was the model appending an invented
  "Note: The image contains …" description. The coordinator now strips that (and `![image](…)`
  placeholders) from `browser-lighton*` submissions, like the local LightOn pipeline does
  (`GlamScribe.Volunteer.clean/1`); cleaned CER on that page is 0.011.
* It **hallucinates on Russian print** (plausible-looking but wrong Cyrillic). Both browser
  models now declare `scripts: ["latin"]` in their lease requests, and the coordinator only
  hands them items whose catalog scripts fit.
* Memory: ~7 GB RSS vs ~3 GB for GLM, so LightOn is the better default only on machines with
  ≥16 GB. The `/contribute` page lets the volunteer choose.

## LightOnOCR-2 1B on the full 50-page eval set (2026-11-26)

`bench_ocr.mjs` (WebGPU q4, 1024 px), scored with the coordinator's cleanup; cer_w per category vs
the GGUF runs. Peak browser RSS 12 GB.

| category | LightOn 1B (browser) | s/page | Chandra Q4 | best other |
|---|---|---|---|---|
| en_pamphlet | **0.002** | 13.7 | 0.000 | |
| en_print | **0.023** | 8.1 | 0.014 | |
| en_typescript | 0.036 | 12.3 | 0.032 | LightOn 4B 0.021 |
| es_ephemera | 0.087 | 10.9 | 0.017 | |
| es_pamphlet | 0.054 | 17.0 | 0.025 | |
| es_poster | 0.321 | 10.4 | 0.326 | (all ~0.33) |
| el_print | 0.036 | 15.0 | 0.049 | LightOn 4B 0.018 |
| table_es / table_zh | 0.275 / 0.273 | ~40 | 0.028 / 0.092 | |
| ru, he, ur, ja, zh, manuscripts, Genizah | 0.19 – 60 (runaway) | | 0.015 – 2.0 | |

Within 0.01 of the best only on **English print** (and posters, where everything fails). The
volunteer routing profile (`PageRouter.choose(_, :volunteer)`) therefore routes Latin-script
printed pages whose catalog language is English (not tables) to `browser-lighton1b`; everything
else goes to the most accurate model, served only to workers that host it.

## Layout detection in the browser (2026-11-26)

`layout.js` runs the same PP-DocLayoutV3 ONNX the CLI runs through Ortex
(`model_server/models/pp_doclayout_v3.onnx`, 134 MB, served by the coordinator at
`/models/layout/`), with `GlamScribe.LayoutModel`'s postprocess and dedupe ported to JS.
`bench_layout.mjs` compares it with `layout_elixir.exs` on the 50 eval images:

| | pages | same regions, same order | mean box IoU (min) | median ms/page |
|---|---|---|---|---|
| WASM, cross-origin isolated (threads) | 50 | 46 | 0.9997 (0.98) | 1300 |
| WASM, not isolated (single thread) | | | | ~5000 |
| WebGPU | fails: onnxruntime-web 1.31's WebGPU MaxPool lacks `ceil_mode`; falls back to WASM | | | |

The 4 differences are borderline: a region at the 0.30 threshold, or two near-tied
reading-order votes swapped. Browser and stb JPEG decoders differ slightly.

* WASM is the default anyway: the GPU is busy with the OCR model.
* `/contribute` and `/volunteer/*` now send `COOP: same-origin` and
  `COEP: credentialless`, so the worker gets threads (4× faster). `credentialless`
  keeps the cross-origin IIIF images loading.
* The worker sends regions shaped like the CLI's whole-page-model output: a `page`
  region carrying the model, then the layout regions with no text of their own, in
  full-page coordinates. Layout is skipped on pages it rotates, as the CLI does.
  Provenance gains `layout_model`, `layout_ms` and `layout_device`.
* The coordinator keeps only well-formed regions (`Volunteer.clean_regions/1`).
* E2E against Phoenix (LightOn 1B, 3 pages including a hidden test page): 12–15 regions
  per page in 1.3 s, after ~15 s of OCR.

### Smaller layout files (2026-11-26)

Variants from `model_server/scripts/quantize_layout_onnx.py` (and an fp16 conversion with
onnxconverter-common), benched with `MODEL=… bench_layout.mjs` and scored with
`score_layout.mjs`: a reference region is found if a same-label region overlaps it at
IoU ≥ 0.5. The reference is the fp32 model in Elixir.

| variant | size | F1 vs fp32 | text-region recall | matched IoU | ms/page | worst page |
|---|---|---|---|---|---|---|
| fp32 (browser) | 134 MB | 0.996 | 0.994 | 0.9997 | 1300 | 2 regions |
| **fp16** | **68 MB** | **0.996** | **0.997** | 0.992 | 1320 | 2 regions |
| int8, transformer only | 113 MB | 0.984 | 0.981 | 0.986 | 1350 | 4 regions |
| uint8, everything | 36 MB | 0.945 | 0.908 | 0.984 | 1690 | 18 regions missed (en_print) |

fp16 halves the download at no measurable cost. Full uint8 drops about 1 in 11 text
regions, so it isn't worth using. **Browsers now load the fp16 file**
(`/models/layout/pp_doclayout_v3_fp16.onnx`). E2E against Phoenix gave the same region
counts as fp32 on the same pages (12 and 15), in 1.3–1.5 s.

## LightOnOCR-3 1B in the browser (2026-11-26)

LightOnOCR-3 comes in 0.8B (Qwen3.5 architecture), 1B (**the LightOnOCR-2-1B
architecture**, "drop-in upgrade") and 4B. Full-precision whole-page evals (mlx-vlm bf16,
1540 px; runs 104 and 105) put both small models level with Chandra 2 overall: cer_w 0.121
(0.8B) and 0.126 (1B) vs 0.122 (Chandra Q4), at ~4–5 s a page vs ~20 s.

**Browser build by weight swap** (`model_server/scripts/export_lighton3_onnx.py`, preset `1b`):
- Start from onnx-community's fp32 LightOnOCR-2-1B graphs. Match every initializer by
  exact value to a LightOnOCR-2-1B checkpoint tensor (or its transpose), and replace it
  with the LightOnOCR-3-1B tensor of the same name.
- Re-quantize like the `*_q4` files: 4-bit, asymmetric, block 32; MatMulNBits, and
  GatherBlockQuantized for the embedding.
- Checks: every weight matched, and only the rope tables were kept. The q4 files are
  byte-for-byte LightOn-2's sizes.
- Tokenizer, processor and chat template stay LightOn-2's: identical vocabulary and
  template, and 3-1B's tokenizer config is in a newer format transformers.js 4.3 can't read.
- Result: 730 MB, loads in 3.5 s, ~44 tok/s on WebGPU, peak RSS 12.7 GB (LightOn-2: 12 GB).

Scored with `score_categories.exs` (same cleanup as the coordinator), q4 at 1024 px in
Chromium:

| category | LightOn-3 1B (browser) | LightOn-2 1B (browser) | accurate pick (Chandra 2) |
|---|---|---|---|
| en_pamphlet | 0.001 | 0.002 | 0.000 |
| en_print | 0.025 | 0.023 | 0.014 |
| es_ephemera | **0.015** | 0.085 | 0.017 |
| es_pamphlet | **0.020** | 0.054 | 0.025 |
| es_poster | **0.173** | 0.320 | 0.326 |
| ru_print | 0.479 (runaway) | 0.730 | 0.015 |
| table_es | 0.247 | 0.249 | 0.025 |
| overall | 0.276 | 0.439 | 0.122 |

q4 at 1024 px loses a lot relative to full precision on Russian (0.014 → 0.479) and on
Spanish tables (0.002 → 0.247). Worth trying 1540 px or q8 for those.

Routing (`PageRouter.choose(_, :volunteer)`): Latin-script printed pages (not tables)
whose catalog language is English **or Spanish** now go to `browser-lighton3-1b`. That
replaces the English-only LightOn-2 rule.

E2E against Phoenix: a browser sorted pages of an English anthology, loaded LightOn-3 1B
on demand and read a contents page and the title page correctly in 2.5–25 s.

The 0.8B isn't exported yet: Qwen3.5 needs a real exporter. onnx-community has done it for
Qwen3.5-0.8B, so it's feasible.

## LightOnOCR-3 0.8B in the browser, and 1B at 1540 px (2026-11-26)

**0.8B export.** Same weight-swap script, preset `0.8b`, onto onnx-community's
Qwen3.5-0.8B graphs (LightOn-3-0.8B is dimension-identical; it only lacks the MTP head).
Qwen3.5 needed transform-aware matching:
- 61 offset RMSNorms (`1 + w`), 18 decay parameters (`-exp(A_log)`) and 18 conv1d
  kernels reshaped.
- 18 linear-attention norms stored bf16-rounded; we write LightOn's full float32 values.
- The 3-D patch-embedding conv is stored flattened and transposed.
- Every initializer was accounted for except the rope `inv_freq` constants.

Result: 700 MB at q4, ~8.4 GB peak RSS.

| page | 0.8B q4, 1024 px | 0.8B vision fp32, 1024 px | 0.8B q4, 1540 px | 1B q4, 1024 px |
|---|---|---|---|---|
| en_print_008 | 0.002 | 0.000 | | |
| es_pamphlet_001 | 0.121 | 0.185 | 0.045 | 0.020 (category) |
| ru_print_005 | 1.07 (runaway) | 0.58 | 0.21 | |
| first token | **~30 s** | ~30 s | **~70 s** | ~2.5 s |

**The 30 s first token isn't our export.** onnx-community's own Qwen3.5-0.8B build takes
the same ~30 s on the same page. Something in the Qwen3.5 graphs (vision encoder or
linear-attention prefill) is slow on onnxruntime-web WebGPU. Until that's found, every
Qwen3.5-architecture model is impractical in a browser: LightOn-3 0.8B and 4B, Chandra 2
(both 4B-class models are dimension-identical to Qwen3.5-4B, so the script could export
them) and OvisOCR3. The 0.8B is installed for benchmarks only, not offered to volunteers.

**1B at 1540 px** (`ocr_LightOnOCR-3-1B-ONNX_webgpu_q4_1540_full50.json`). The 1024 px
losses came from resolution, not quantization: at 1540 px the browser build matches full
precision. Costs: peak RSS rose to 24 GB over the run (12.7 GB at 1024 px; possibly
accumulation rather than per page), and some pages are slow.

| category | 1B, 1024 px | 1B, 1540 px | 1B full precision | accurate pick |
|---|---|---|---|---|
| ru_print | 0.479 | **0.012** (53 s) | 0.014 | 0.015 Chandra |
| es_pamphlet | 0.020 | 0.014 | 0.014 | 0.025 Chandra |
| es_poster | 0.173 | 0.088 | 0.089 | 0.326 Chandra |
| med_latin | 0.187 | 0.158 | 0.138 | 0.155 Chandra |
| table_es | 0.247 | 0.031 (112 s) | 0.002 | 0.025 Chandra |
| en_handwriting | 0.143 | 0.082 | 0.082 | 0.068 Chandra |
| ar_manuscript | 0.207 | 0.169 | 0.165 | 0.122 Chandra |
| en_print | 0.025 | 0.042 | 0.042 | 0.014 Chandra |
| el_print | 0.043 | 0.181 | 0.199 | 0.018 LightOn 4B |
| en_typescript | 0.118 | 0.141 | 0.142 | 0.021 LightOn 4B |

## What the browser can cover (gap analysis, 2026-11-26)

"Passable" = within ~0.01 cer_w of the model volunteers would otherwise need a
command-line machine for, measured in a browser where possible.

| content | browser today | passable in a browser with... | blocked by |
|---|---|---|---|
| English print, pamphlets | **yes** (LightOn-3 1B, 1024 px) | | |
| Spanish print, pamphlets, ephemera, posters | **yes** (1024 px; 1540 px is better still) | | |
| **Russian / Cyrillic print** | no | **per-page resolution: 1540 px** (0.012, better than Chandra) | memory at 1540 px |
| Medieval Latin manuscripts | no | 1540 px (0.158 vs 0.155) | memory; 2-page sample |
| Spanish tables | no | 1540 px (0.031 vs 0.025), but ~110 s/page | speed |
| English handwriting | no | close at 1540 px (0.082 vs 0.068); region mode might close it | |
| Greek print, typescript, Chinese tables | no | LightOn-3 4B in the browser (0.018 / 0.021 / 0.061) | Qwen3.5 WebGPU slowness |
| Japanese woodblock, Chinese TOC | no | LightOn-3 0.8B (0.119 at full precision, best of all) or OvisOCR3 (0.035) | Qwen3.5 WebGPU slowness |
| Hebrew print | no | Tesseract.js is 0.073 vs Chandra 0.036: a fast first reading only | accuracy |
| Arabic-script print/manuscripts, Hebrew/Greek manuscripts, Genizah | no | nothing small is close | model quality |

Two levers would widen browser coverage most:
1. **Per-page resolution.** The route already carries the model; it could also carry the
   page size to read at (1540 px for Cyrillic print and Latin manuscripts). That needs
   the memory growth at 1540 px understood first.
2. **The Qwen3.5 WebGPU slowness.** Profile which op is slow (e.g.
   `ort.env.logLevel = "verbose"` / ORT profiling). Fixing it unlocks LightOn-3 0.8B
   (CJK, woodblock) and 4B (Greek, typescript, tables), whose exports are already
   scripted.

Region mode, reading layout crops separately now that layout runs in the browser, is the
third lever: it's how LightOn 4B wins on typescript and tables locally. Unmeasured in the
browser.

## Region mode, per-page resolution and the Qwen3.5 prefill fix (2026-11-27)

### Per-page reading settings

The route now says how a browser reads a page: `read: {max_side, mode}` with mode
`page` or `regions` (`PageRouter.browser/1`, `read_options/2`). `worker.js` follows it.
In region mode it fetches a 2400 px image, runs layout, reads each text region cropped at
up to `max_side` px and submits regions **with their own text**, which the item viewer
shows box by box. Whole-page readings keep their text on the page; the viewer now shows
it, instead of a list of empty boxes.

### Memory at 1540 px

The same page six times at 1540 px held steady at ~7.7 GB RSS (`_memrepeat.json`), so
there's no leak. The 24 GB peak over the earlier 1540 px run comes from particular heavy
pages (long outputs, tables). `bench_ocr.mjs` now records RSS per page
(`rss_trace`), kills the browser above `MAX_RSS_MB` (default 20000) and saves results
page by page. During one session the machine ran out of memory. The cause was ~50 GB of
leftover local model servers (llama-server, mlx_vlm) plus full swap, not a browser model:
re-run under the guard, the 0.8B peaked at 14.5 GB over all 50 pages and the 4B at
13.5 GB on a page. The guard did fire once: the 0.8B at 1540 px on a Japanese woodblock
page passed 22 GB.

### Region mode (LightOn-3 1B q4, regions cropped at up to 1540 px)

`REGIONS=1 bench_ocr.mjs …`. `_regions1540_full50.json` is the raw run;
`_regions1540_nocontainer.json` rescored offline after skipping **container regions**
(a layout box holding ≥ 2 other text boxes, whose text was read twice). The skip is
now in `ocr.js` (`readableRegions`), along with a whole-page fallback for pages
with no text regions (visual pages scored 1.0 because their only region was an image).

| category | page 1024 | page 1540 | regions 1540 | accurate pick |
|---|---|---|---|---|
| el_print | 0.043 | 0.181 | **0.037** | 0.055 |
| en_typescript | 0.118 | 0.141 | **0.054** | 0.021 |
| en_print | **0.025** | 0.042 | 0.045 | 0.027 |
| he_print | 0.583 | 0.429 | 0.135 | 0.033 |
| es_pamphlet | 0.020 | **0.014** | 0.247 (reading order) | 0.024 |
| ru_print | 0.479 | **0.012** | 0.097 | 0.022 |
| table_es | 0.247 | **0.031** | 0.164 | 0.026 |
| en_handwriting | 0.143 | **0.082** | 0.137 | 0.068 |

Regions win on Greek and typescript and lose on multi-column pages, where layout's
reading order differs from the transcription's. Peak RSS 18.7 GB.

### Routing (volunteers)

`PageRouter.browser/1` sends pages to `browser-lighton3-1b` where it's within ~0.01
cer_w of the accurate pick:

| pages | read | browser | accurate |
|---|---|---|---|
| English print, pamphlets | page, 1024 px | 0.025 | 0.027 |
| Spanish print, ephemera, posters, tables | page, 1540 px | 0.014 / 0.088 / 0.031 | 0.024 / 0.357 / 0.026 |
| **Russian / Cyrillic print** | page, 1540 px | 0.012 | 0.022 |
| **Greek print** | page, 1024 px | 0.043 | 0.055 |
| **Latin medieval manuscripts** | page, 1540 px | 0.158 | 0.157 |
| **Japanese woodblock** (`browser-lighton3-4b`, opt-in) | page, 1024 px | 0.104 | 0.134 |

Each category has 2 eval pages, so treat these as indicative. Region mode is better on
Greek (0.037), but the 1B peaked at 18.3 GB in region mode (every crop size grows
WebGPU's buffer cache) vs 12.7 GB on whole pages, so nothing is routed to it yet.

Worker check against the stub coordinator (`STUB_PAGES=page=mode:px node serve.mjs`,
`e2e.mjs`): a Russian page read whole at 1540 px (0.016), a Greek page region by region
(0.050, 9 of 18 regions with text) and an image-only page that fell back to a
whole-page reading (0.300) were all submitted with `provenance.read`.

### The Qwen3.5 prefill fix

Each of the 18 linear-attention (Gated DeltaNet) layers in onnx-community's Qwen3.5
decoder does its prefill with an ONNX `Scan`, one step per token. WebGPU has no Scan, so
~1000 image tokens ran one at a time on the WASM CPU: that was the 30 s first token.

`model_server/scripts/chunk_gdn_prefill.py` replaces each Scan, either with the fused
`com.microsoft.LinearAttention` op (`update_rule="gated_delta"`, which the
onnxruntime-web in transformers.js 4.3.2 has a WebGPU kernel for) or with a chunked
matmul form (chunks of 64; a loop-free block-doubling triangular inverse, because the
`(I-A)(I+A²)…` product blows up on near-identical keys). Both match the Scan on ORT CPU
(logits ≤ 7e-5 abs, argmax identical, at 1–1100 tokens, through decode steps and
continued prefill).

In the browser the 0.8B's **first token fell from ~30 s to 3.3 s** with either variant,
output unchanged. `export_lighton3_onnx.py` now applies the LinearAttention rewrite to
the Qwen3.5 presets and verifies it.

**LightOn-3 0.8B q4 with the fix, all 50 pages at 1024 px** (`ocr_LightOnOCR-3-0.8B-ONNX-linattn_webgpu_q4_1024_full50.json`):
now fast (first token ~2 s, ~30 tok/s, 14.5 GB peak), but q4 at 1024 px loses what made
the full-precision 0.8B interesting: Japanese woodblock 0.194 (full precision 0.119,
accurate pick 0.134), Chinese TOC 0.144 (0.084 / 0.029), typescript 0.051, Greek 0.179,
Russian 0.713. At 1540 px Greek (0.192), typescript (0.118) and Hebrew (0.188) were no
better, and a woodblock page passed 22 GB. **Nowhere better than the 1B; not offered.**

**LightOn-3 4B** (`export_lighton3_onnx.py 4b`): exported and verified (all weights
matched; 2.7 GB q4 decoder split over 2 files; 3.3 GB download in all). In the browser:
loads in 10 s, first token 6 s, 17 tok/s. First full run was garbage ("Mental Sandbox",
"The user wants me to convert…"): transformers.js takes the chat template from
`tokenizer_config.json`, and base Qwen3.5-4B's turns thinking on by default. The export
now writes LightOn's template there (`_full50_thinking_BAD.json` is that run).

All 50 pages, q4, 1024 px (`ocr_LightOnOCR-3-4B-ONNX_webgpu_q4_1024_full50.json`),
peak 18.4 GB:

| category | 4B browser | 1B browser (best) | accurate pick |
|---|---|---|---|
| ja_woodblock | **0.104** | 0.418 | 0.134 |
| table_zh | **0.067** (110 s/page) | 0.220 | 0.092 |
| zh_toc | 0.052 (0.043 at 1540 px) | 0.323 | 0.029 |
| en_typescript | 0.066 (0.083 at 1540 px) | 0.054 regions | 0.021 |
| med_greek | 0.415 | 0.584 | 0.468 |
| el_print | 0.258 | 0.037 | 0.055 |
| ru_print | 0.659 | 0.012 | 0.022 |

So the 4B adds Japanese woodblock (routed; volunteers opt in, ~18 GB) and Chinese
tables, which the router can't tell apart from Chinese TOCs (both `table_or_toc`), where
it falls short. Elsewhere the 1B is as good or better.

## Region-mode memory, Chandra 2 for Hebrew print (2026-11-27)

### Region mode: the cause was image area, not WebGPU's buffer cache

ORT's WebGPU storage-buffer cache mode (`BUFFER_CACHE=lazyRelease`, passed as
`session_options.extra.ep.webgpuexecutionprovider.storageBufferCacheMode`) made no
difference: on 14 Arabic/Greek/handwriting/typescript pages both modes passed 20 GB on the
same page. A per-process breakdown (`rss_trace` now records browser / renderer /
gpu-process MB) showed the growth in the **renderer**, jumping when one large image was read
and never coming back down. That looks like the WASM heap keeping its high-water mark. The
vision encoder's cost grows with the square of the patch count, so the largest crop sets
the peak (one page with no text regions fell back to a 1540 px whole-page read).

Fix (`ocr.js`): crops are capped at **~1 MP of area** (`cropPixels`) as well as `cropMax`
on the long side, so narrow text lines keep full resolution and big blocks are scaled; the
no-text fallback reads the page at `pageMax` (1024). All 50 pages
(`ocr_LightOnOCR-3-1B-ONNX_webgpu_q4_regions1540_cap1m_full50.json`): **peak 10.0 GB**
(was 18.7), renderer flat at ~7 GB. Greek 0.037, typescript 0.054 and Hebrew 0.135
unchanged; Arabic manuscripts 0.183 → 0.230 (not browser-routed); visual pages 1.0 → 0.313.

**Routed:** Greek print now reads region by region (`%{mode: "regions", max_side: 1540,
page_max_side: 1024}`); `page_max_side` is the size for a whole-page reading when region
mode can't run (layout off, a rotated page, no text regions), since Greek at 1540 px whole
page is 0.181. Typescript stays with command-line volunteers (0.054 vs 0.021).

### Chandra 2 in the browser (Hebrew print)

Chandra 2 was only out of the browser because of the Qwen3.5 prefill (fixed above): it is
`Qwen3_5ForConditionalGeneration` at Qwen3.5-4B's dimensions. `export_lighton3_onnx.py
chandra2` exports it (all weights matched; the checkpoint's extra MTP head and an
`lm_head` identical to the tied embeddings are skipped). Two fixes were needed:

* Chandra's `preprocessor_config.json` has no `processor_class`, so transformers.js loaded
  an image processor without a tokenizer: the base's (same image settings) is kept.
* Its `generation_config` stops only on `<|endoftext|>`; the turn ends with `<|im_end|>`,
  so it repeated the page as a new "assistant" turn up to the token limit. The export now
  adds the tokenizer's eos.

Hebrew print, 2 pages, q4 (`ocr_chandra-ocr-2-ONNX_webgpu_q4_*_he*.json`):

| read | poster (4a88) | dense text (a27f) | cer_w | peak |
|---|---|---|---|---|
| whole page 1024 px | 0.172 | 0.060 | 0.128 | 15.4 GB |
| whole page 1540 px | 0.059 | killed | | >20 GB |
| regions (1 MP crops) | 0.129 | 0.041 | 0.095 | 17.3 GB |
| **whole page, 1.2 MP** (~1350 px) | 0.074 | **0.024** | **0.054** | 15.1 GB |
| whole page, 1.45 MP | 0.060 | killed | | >20 GB |
| server Chandra 2 (Q4 GGUF, 2000 px) | 0.043 | 0.024 | 0.036 | |
| accurate pick (Chandra 2 MLX) | | | 0.033 | |

~17 tok/s, ~110 s/page. **Routed** (`browser-chandra2`, whole page capped at 1.2 MP),
opt-in like the 4B. It misses the ~0.01 bar (0.054 vs 0.033) but is the best a browser
does on Hebrew print (LightOn 1B 0.135, Tesseract.js 0.073); the gap is the poster page,
which wants more resolution than fits in memory. Worker check against the stub: Greek
regions 0.050, Hebrew 0.024, both accepted.

### dots.mocr (llama.cpp, for command-line volunteers)

`prithivMLmods/dots.mocr-GGUF` Q8_0 + f16 projector, whole page at 2000 px (eval runs
`dots-mocr-gguf-q8` and `dots-mocr-layout-gguf-q8`). Plain-OCR prompt: overall 0.185 vs
0.086 for the accurate table; best anywhere on Spanish tables (0.015 vs 0.026) and Spanish
ephemera (0.013), level on Greek print (0.053), but Chinese tables 0.109, TOCs 0.046,
Hebrew 0.295 and Russian 0.493 (loops). Its structured prompt (JSON layout, tables as HTML;
`GlamScribe.DotsLayout`) reads the one Chinese table page best of any model (**0.075** vs
0.092) at 9 s/page, TOCs 0.040, but loses one Spanish table (0.415). Not routed: the
table_zh result is a single page. A browser build would need a real exporter (custom
1.2B vision encoder), not a weight swap.

### Chinese tables: more eval pages, dots.mocr under browser conditions (2026-11-27)

The `table_zh` category had one page. Seven more were transcribed by hand from
full-resolution crops (independently of model output; not yet adjudicated): three more
handwritten-stencil pages of 全椒县档案馆指南 (pp. 78, 81, 87), and one page each from four
items the user suggested: 商丘县档案馆指南 p. 200 (letterpress ruled grid), 重庆市档案馆简明指南
p. 323 (unruled holdings list), 泉州市档案馆指南 p. 224 (modern wide table with long cells),
北京西城区档案馆指南 p. 524 (modern four-column table).

Fixes found on the way:

* Eval hints gave `table_*` categories no script, so the old table page was routed as
  Arabic and the "accurate pick" of 0.092 was Chandra by accident. Real pages carry the
  catalog language, which sends Chinese to Ovis; `table_<lang>` now takes its language's
  hint.
* The text GT now gives two-level headers in reading order (top row, then sub-headings),
  as printed and as every model reads them; the flattened "parent/child" header stays in
  `.table.json` for the structure score. The scorer folds the CJK ditto mark 〃 into `"`.
* Runs 109-111 and 114 sent no prompt (module attribute order bug in `models.ex`) and are
  marked INVALID.

8 table pages + 2 TOC pages (cer_w; runs 108, 112, 113, 115-118; browser
`ocr_LightOnOCR-3-4B-ONNX_webgpu_q4_1024_zh_tables.json`):

| pipeline | table_zh (8) | zh_toc (2) | s/page |
|---|---|---|---|
| Ovis (current pick for Chinese) | 0.081 | **0.023** | 6 |
| Chandra 2 Q8, 2000 px | 0.028 | 0.052 | 20 |
| dots.mocr plain, Q8 2000 px | 0.036 | 0.052 | 6 |
| dots.mocr structured, Q8 2000 px | 0.028 | 0.040 | 8 |
| dots.mocr structured, Q8 ~1 MP | 0.097 | 0.026 | 8 |
| dots.mocr structured, Q4 ~1 MP | 0.105 | 0.035 | 7 |
| **LightOn-3 4B, browser q4 1024 px** | **0.024** | 0.052 | ~80 |

dots is deterministic here (two identical repeat runs). At browser-like resolution its
lead goes: at ~1 MP it reads the unruled 重庆 list as two column blocks (names, then
numbers; 0.57) and loses a little elsewhere. **A browser dots build isn't worth it**: the
LightOn-3 4B we already ship is best on Chinese tables. Ovis, the current pick for all
Chinese pages, is the weakest on tables but best on TOCs, and the router can't tell the
two apart (both `table_or_toc`).

## Tables vs tables of contents (2026-11-28)

The page classifier has one label for both, but on Chinese pages the best
readers are opposite: OvisOCR3 reads TOCs best (cer_w 0.023) and tables worst
(0.081); the LightOn 3 4B in a browser and Chandra 2 read tables best (0.024 /
0.028) and TOCs worse (0.052). PP-DocLayoutV3 labels the two apart.

`GlamScribe.TableKind` (browsers send their layout regions raw and the
coordinator applies it): a `table`/`toc` region
counts when its score is ≥ 0.9, it covers ≥ 8% of the page and text regions
cover < 50% of it. Each condition removes a real false positive: low-score
"tables" are newspaper columns, two-column verse and colour charts (0.31–0.82;
real tables 0.94–0.98 bar one at 0.36); a Hebrew masthead covers 3%; a box
drawn around a numbered list has its items detected as text (85% covered).

- Eval pages: 9/10 tables, 2/2 TOCs, no false positives (the missed table
  still routes as a table through the classifier's `table_or_toc`).
- 4,768 sampled collection pages: 2.6% tables (8/9 of a random sample are),
  2.1% TOCs (6/6).
- Browser layout results on the 50 original eval pages give the same calls.

Routing (`PageRouter`): Chinese tables, and Chinese table-or-TOC pages the
layout model can't call, go to the 4B in a browser for volunteers (1024 px
page, as measured) and to Chandra 2 for the accurate profile; Chinese TOCs stay
on Ovis everywhere (no browser model is close, so they queue for command-line
workers). A table PP finds on a page the classifier called "simple" now counts
as one: English print with a table no longer goes to the 1024 px browser read.
Route tasks run the layout model on the 1600 px image they already fetch for
the script model (~1.3 s on WASM; browsers already load it for OCR regions).

## Dense pages: the browser's output-token limit; table banding (2026-11-28)

Browser reads stop at 2048 new tokens (region crops at 1024). 5–10% of browser
reads hit it: some are loops (Genizah fragments), but several are simply dense
pages. The 1B at 1540 px with 8192 tokens:

| page | 2048 tokens | 8192 tokens | tokens, time |
|---|---|---|---|
| Spanish table c6513aac | 0.060 | **0.004** | 4370, 217 s |
| Spanish table 706be4aa, 8ccffee5 | 0.001, 0.035 | same (never hit the limit) | |
| Spanish schedule grid 1d49a027 (19k chars) | 0.965 | 0.704 | 8192 (cap), 518 s |
| Greek festival programme 84d844c6 | 0.638 | 0.547 | 2504, 106 s |
| Russian magazine acc0fabb_017 | 0.009 | 0.009 | 1432 |

Peak 13.7 GB. On the three ordinary Spanish tables the browser 1B with 8192
tokens is the best reader of any kind (cer_w 0.012; best native Qwen 4B →
Chandra 0.034, Chandra 2 0.095). Routes can now carry `max_new_tokens` in their
read options (worker.js passes it to recognize; eval variant run 136). The
schedule grid stays bad for every model (best: Chandra 2, 0.44): the router
can't tell a calendar grid from a table, and it is 73% of the table_es text, so
the routing review flags that it decides the Spanish-table call.

**Banding (tried, not kept).** Reading tall table regions in horizontal bands
cut at row gaps/rules (region mode) did not help: the grid isn't a table to
PP-DocLayoutV3 (126 text regions, one per cell), and where tables were banded
the 1B in region mode stayed far behind whole-page reads (Spanish c6513aac 0.31
→ 0.18 banded vs 0.004 whole page at 8192 tokens; Chinese tables 0.13–0.73
banded vs 0.002–0.098 for the 4B whole page). Code removed.

Follow-up (2026-11-28): the schedule-grid page (table_es__1d49a027_001) was
dropped from the eval set as an edge case. Spanish tables then rest on three
pages: the browser 1B at 1540 px with 8192 tokens 0.0085, best native Qwen 4B →
Chandra 0.0335, so the routing review proposes that browser read for
volunteers (and Qwen 4B → Chandra for the accurate profile, within 0.01 of
Ovis).

## Greek print: 8 pages; routing evidence only from runs with layout (2026-11-28)

el_print grew from 4 to 8 pages: a polytonic book page (Lambros), a
polytonic refugee-relief report page with a 30-row table, a modern colour
leaflet and a 1995 newspaper clipping, all from Figgy items. Routing evidence
now counts only eval runs made with layout on (production always runs the
layout model; page-mode pipelines keep its regions): the whole-page
`nemotron (no layout)` and `chandra (no layout)` runs are out, and Nemotron
Parse is measured as the production `nemotron-page` pipeline (run 137 on all
pages, 141 on Greek). On 8 Greek pages: Chandra 2 0.037, Qwen 4B → Chandra
0.038, LightOn 4B 0.040, Nemotron Parse 0.077; the best browser read (1B,
region mode) 0.164. So the earlier "Greek → Nemotron" proposal (2 no-layout
pages) is gone; the review proposes Chandra 2 for both profiles, which takes
Greek print off the browser.

Per page the averages hide a split by orthography, not by material:
Nemotron Parse is the best reader on 6 of 8 Greek pages (0.003–0.046) but
collapses on the polytonic table page (0.527); the browser 1B is fine on
modern monotonic Greek (0.02–0.06) and fails on polytonic print (book page
0.389, table page 0.631). Chandra 2 is steady on all eight (0.006–0.111).
The router can't tell monotonic from polytonic Greek today; the catalogue
date (polytonic was official until 1982) or a crop-model class could, and
would let monotonic Greek go back to the browser.

### Routing monotonic vs polytonic Greek from the catalogue

`GlamScribe.GreekOrthography` reads the item's catalogue record: a
Greek-script title with polytonic marks (Unicode Greek Extended) → polytonic;
a year before 1982 (range start) → polytonic; a Greek-script title without
them → monotonic; a year from 1982 on → monotonic; Ancient Greek →
polytonic; otherwise unknown, routed as polytonic. On the 8 eval pages
(catalogue title and date stored in the pages files as `catalog`) it gives 5
monotonic (Greek-script poster titles, one dated 1998) and 3 polytonic (the
1884 book, the 1909 report, a 1980–86 poster that does use some polytonic
marks), which matches the ground truth's spelling.

The router now has two Greek cells. Both keep the old choice as their
default until approved. Proposals:

* Greek print, monotonic (5 pages): Nemotron Parse 0.006, Chandra 2 0.031;
  the browser 1B (region mode) 0.057, outside the 0.01 bar, so volunteers get
  Nemotron Parse (0.63B, a command-line model).
* Greek print, polytonic or undated (3 pages): Qwen 4B → Chandra 0.049,
  Chandra 2 0.053 (flagged: within 0.01); every browser read 0.33 or worse.

### Chandra 2 in the browser on Greek (2026-11-28)

It had only been benched on Hebrew print. On the 8 Greek pages (1540 px,
1.2 MP cap, q4 WebGPU; ~2 min/page, peak RSS 18.8 GB):

| page | orthography | 2048 tokens | 8192 tokens | native Chandra 2 |
|---|---|---|---|---|
| 43624dee book (1884) | polytonic | 0.054 | (same) | 0.039 |
| 32a01019 table (1909) | polytonic | 0.595 (cut off) | 0.093 | 0.052 |
| 90bfc96f poster (1980–86) | polytonic | 0.116 | (same) | 0.111 |
| 72a9f7ec poster | monotonic | 0.011 | (same) | 0.006 |
| 957ac153 poster | monotonic | 0.005 | (same) | 0.009 |
| 335b4bc8 poster | monotonic | 0.046 | (same) | 0.034 |
| 84d844c6 poster | monotonic | 0.353 (cut off) | 0.012 | 0.006 |
| 14338316 leaflet | monotonic | 0.619 (cut off) | 1.617 (loops) | 0.041 |

"(same)": pages that stopped under 2048 tokens read identically with a
higher cap, so the 8192 read (run 155) reuses them. With 8192 tokens browser
Chandra is the only browser read that handles polytonic Greek (cer_w 0.080
vs Qwen 4B → Chandra 0.049, outside the bar), but on the dense leaflet
(16k chars, small type at 1.2 MP) it misreads and then repeats one sentence
to the token limit. Monotonic cer_w is dominated by that page. Neither cell
changes: modern Greek → Nemotron Parse, polytonic → Qwen 4B → Chandra.

## Nemotron 3.5 Parse in the browser (2026-11-28)

**Verdict: feasible, and it already runs.** A hand-written ONNX export runs in
onnxruntime-web 1.31.1 on WebGPU in our bench harness: 461 MB download (q4),
**2.7 GB peak RSS**, 42–58 tok/s, 26–188 s a page. On the 5 monotonic Greek
pages, browser q4 scores cer_w **0.046** with production post-processing, against
0.006 native. All of the gap is one page whose text came out labelled
`<class_Picture>`, and production drops those blocks. If Picture text is kept,
cer_w is **0.012**, better than Chandra 2 (0.031) and LightOn-3 1B region mode
(0.057). Quantization makes the reads noisy, so this needs more eval pages
before routing changes.

**Architecture.** `RadioMBartPrefixForCausalLM`: a C-RADIOv4-SO400M ViT (27
blocks, 1152 wide, 16 heads, patch 16) runs on NaViT-packed patches of the page
at up to 2048×1664 (H×W, never upscaled, padded white to 16 rows and 64
columns). Its learned 128×128 position grid is resampled to the content size.
The neck merges 4 patches per row and adds 1 summary token, so the decoder
gets rows·cols/4 + 1 prefix embeddings (1411–2882 on these pages). The decoder
is 10 mBART layers used as a causal prefix LM: no cross-attention, no position
embeddings, GQA 16/8, tied embeddings, vocab 72512, Nougat byte-level BPE.
There is no transformers.js class for it, and no Florence/Donut relative fits,
because there is no encoder-decoder cross-attention. On HF, `XDcobra/Nemotron-3.5-Parse-ONNX`
(fp16/int8, react-native onnxruntime, 0 downloads) is not a transformers.js build.
We did not use it.

**Export** (`nemotron_export.py`; weights from the local MLX bf16 build, so no
download). We reimplemented the model in torch (~150 lines, mirroring
mlx-vlm's `nemotron_parse_v3_5`) and exported it with the legacy `torch.onnx.export` as
three graphs:
`vision_encoder` (patches[N,768] plus the position-resampling matrices
pos_wy[R,128] and pos_wx[C,128], which the caller computes) → `image_embeds`; `embed_tokens`;
`decoder_model_merged` (inputs_embeds, attention_bias[T,S], KV cache →
last-position logits only). Quantized like our other builds (MatMulNBits block
32 asymmetric). The torch module and the ONNX fp32 graphs give identical
tokens (first 300 on 335b4bc8); against MLX they reach the same CER on 4 of 5
pages. Two things mattered for the browser:
* Vision attention is unrolled per head. At 11.5k tokens a [16,N,N] score
  tensor would be 8.5 GB per layer; one head's is 0.5 GB.
* The decoder takes its causal mask as an input and does GQA by reshaping,
  without repeat_interleave. The first graph built the mask from shape ops
  inside the graph and ran per head, and decoded at **7 tok/s**. With these
  changes it decodes at **51–58 tok/s**.

Browser runner: `nemotron.js` (onnxruntime-web directly; the tokenizer comes from
transformers.js; KV cache stays on the GPU), wired into `glm.html` when the
model name contains "Nemotron". So `bench_ocr.mjs 8777 webgpu q4 0 <pages> ocr-runner/Nemotron-3.5-Parse-ONNX`
works, and so does the dtype `{"vision_encoder":"q8"}`. Score the runs with `score_nemotron.exs`,
which applies PageProcessor's `:nemotron` post-processing to the raw output.

| CER (production post-processing) | native MLX bf16 (run 141) | ONNX fp32 (CPU) | **browser q4** | browser q4, vision q8 | ref chars |
|---|---|---|---|---|---|
| el_print__14338316_001 | 0.0041 | 0.0042 | 0.0051 | 0.0315 (skipped a paragraph) | 8915 |
| el_print__335b4bc8_001 | 0.0082 | 0.0340 | 0.0095 | 0.0109 | 1476 |
| el_print__72a9f7ec_000 | 0.0049 | 0.0049 | 0.0049 | 0.0065 | 640 |
| el_print__84d844c6_001 | 0.0034 | 0.0034 | 0.0164 | 0.0042 | 2656 |
| el_print__957ac153_000 | 0.0457 | 0.0457 | **0.8598** (text inside a Picture block) | 0.0425 | 642 |
| **cer_w, 5 monotonic Greek** | **0.006** | 0.009 | **0.046** (0.012 keeping Picture text) | 0.024 | |
| en_print__df64d289_008 | 0.0032 | | | 0.0032 | 1252 |
| en_print__df64d289_017 | 0.0984 | | | 0.0931 | 769 |

* q4 in the browser matches onnxruntime CPU q4 almost exactly (0.0051 vs
  0.0044 on the big page; the other four are identical). So WebGPU is faithful,
  and the gap comes from quantization. A swap test on 957ac153 found the
  cause: vision q4 with an fp32 decoder still fails (0.82), while fp32 vision
  with a q4 decoder is fine (0.043). The q4 decoder is lossless enough.
* q8 vision (MatMulNBits 8-bit; it runs on WebGPU, 516 MB instead of 291 MB)
  fixes 957ac153 but skips a paragraph on the big page. Each quantization
  shifts which pages a greedy 0.6B read derails on. Even the fp32 ONNX graph
  (from bf16 weights) differs from MLX on 335b4bc8 (0.034 vs 0.008). Five
  pages cannot separate q4 from q8. Both are within noise of Chandra 2, and
  better than every other browser read.
* Speed (M1 Ultra, WebGPU): vision encoder 4.8 s for 54×104 patches (a
  landscape page fitted to 1664 wide) and 23.5 s for 125×92 (portrait, 2000 px
  tall). Decoding runs 55–58 tok/s, falling to 42 tok/s at 7.3k tokens. Pages
  take 26–56 s; the 8.9k-char leaflet takes 188 s (7289 tokens). Native MLX
  takes 4–20 s a page. Model load (session creation, local server) takes 16–19 s.
* Memory: peak RSS **2.7 GB** (q4) and 3.0 GB (q8 vision), against about 7 GB for
  LightOn-3 1B and about 18 GB for Chandra 2. It would fit on most volunteer machines.
* Download: vision 291 MB + decoder 122 MB + embed 48 MB + tokenizer 7.6 MB
  = **~470 MB** (q4), or ~690 MB with q8 vision.
  *Note (publishing, 2026-11-29):* the q4 data files on disk had grown to
  ~880 MB because onnx appends to an existing external-data file and the
  quantize step had been re-run, leaving a dead second copy in each (vision
  582 MB, decoder 244, embed 95). Repacked (bit-identical outputs): vision
  291 MB + decoder 122 + embed 48 = **~460 MB**, as measured above.
  `nemotron_export.py quantize` now deletes the old files first. The other
  builds had no dead data.

**Licence.** Weights are under OpenMDW-1.1 (permissive: "deal in the Model Materials
without restriction"). Redistribution only requires shipping the licence text and
NVIDIA's notices: `LICENSE`, `THIRD_PARTY_NOTICES.md`, and
`TOKENIZER_ATTRIBUTION.md` (the tokenizer is MIT, from Nougat). The export copies all
three, so `ocr-runner/Nemotron-3.5-Parse-ONNX` is fine to publish. For a published
build, re-export from NVIDIA's fp32 safetensors instead of the bf16 MLX copy
(same script, different loader).

**Not done.**
* WASM/CPU: not tried. The vision encoder's 0.5 GB per-head scores would fit,
  but it would be slow.
* worker.js / coordinator wiring: not done (no `browser-nemotron` pipeline,
  no routing changes).
* The `<class_Picture>` drop: post-processing could keep Picture blocks whose
  text is long. That is an Elixir change and is not made here, but it is what
  turns q4 from 0.046 into 0.012.
* fp16 vision weights (fp32 compute) as a middle ground.
* More monotonic Greek and English pages, to measure q4 against q8 properly.

Files: `nemotron_export.py` (export, quantize `[bits] [graphs]`, CPU reference
runs `torch|ort|ort_q4 IMAGES` with `SFX_<graph>` overrides), `nemotron.js`,
`score_nemotron.exs` (`KEEP_PICTURE=1` what-if), `glm.html` (Nemotron hook),
and results `results/ocr_Nemotron-3.5-Parse-ONNX_webgpu_{q4_0_el_mono,mixed_0_el_mono_en}.json`
and `results/nemotron_ort_*_cpu.jsonl`. Weights are in
`models/ocr-runner/Nemotron-3.5-Parse-ONNX/` (gitignored; 4.0 GB including
the fp32 graphs kept for re-quantizing).

### Nemotron Parse as a volunteer pipeline (2026-11-28)

* Picture blocks: `PageProcessor.nemotron_text/1` (the one cleanup, native
  and browser) keeps a `<class_Picture>` block's text when it has at least 40
  letters; shorter ones (logo text, "129°", "#1") are still dropped. Browser
  q4 on the 5 monotonic Greek pages: 0.046 → 0.012 (the poster page 0.86 →
  0.109; its read now keeps the poster's text).
* Pipeline `browser-nemotron`: `ocr.js` MODELS entry with
  `runner: "nemotron"`, which `worker.js` loads through `nemotron.js`
  (onnxruntime-web; provenance says so). The worker sends the raw tagged
  output and the coordinator cleans it (`Volunteer.clean/1`); the bench
  importer scores `raw` the same way. Route read: whole page, fetched at
  2048 px (Nemotron fits pages in 2048×1664); no region mode, so a regions
  read falls back to the whole page. Rotated pages are turned upright first.
* End to end against the stub coordinator (`STUB_PIPELINE=browser-nemotron`,
  e2e.mjs): loads in 17 s, reads the poster, submits (HTTP 201).
* Routing: imported as run 157; the monotonic Greek cell proposes
  `browser-nemotron` for volunteers (0.012 vs native Nemotron Parse 0.006,
  flagged: near the bar, 5 pages). Not approved yet.
* Published as `tpendragon/Nemotron-3.5-Parse-ONNX` (with the other three
  builds, `publish_hf.sh`). Volunteer check with no local copy
  (`NO_LOCAL_MODELS=1 node serve.mjs`, e2e.mjs): the worker downloads the
  q4 graphs and tokenizer from the Hub in 27 s, reads a monotonic Greek
  page (el_print__335b4bc8_001) in 31 s with the same 1325 tokens as the
  local build, and submits (HTTP 201).
* Native check of the picture rule: `nemotron-page` rerun on all eval pages
  (run 156) against run 137: 3 of 70 pages change, all better (Genizah
  fragment 1.00 → 0.71, Urdu print 0.68 → 0.51, a Spanish table 0.20 →
  0.12); none worse.
* Publishing: `browser_worker/publish_hf.sh` uploads the four builds (q4
  graphs, configs, licences, a card from `browser_worker/model_cards/`).

## Chandra 2 in the browser at 2.6 MP (2026-11-29)

**The 1.2 MP cap was the decoder's logits, not the GPU.** The onnx-community
style decoder returns `logits` for every prompt position. For a page that is
1,600–3,000 positions × a 248,320-token vocabulary, i.e. 1.6–2.7 GB of fp32,
which WebGPU refuses to download in one buffer ("Failed to download data from
buffer"). Generation only reads the last position, so
`model_server/scripts/last_token_logits.py` puts a `Slice` in front of
`lm_head`. The output is identical, prefill is faster (the 2560 × 248k matmul
runs on one row), peak RSS drops to ~11–12 GB, and the weights are untouched.
Published to the Hub (`tpendragon/chandra-ocr-2-ONNX`, commit `d907bef`), and
`ocr.js` pins that revision so browsers that cached the earlier decoder
fetch the new one. The LightOn 3 decoders have the same shape and aren't
patched yet.

**The next ceiling is the vision encoder, at ~2.6 MP.** It uses global
16-head attention; at 3.0 MP and above the wasm side fails ("memory access out
of bounds"). Splitting the encoder over horizontal bands fits, but breaks
reading: the decoder treats the first band as the whole page (handwriting CER
0.37). `lazyRelease` vs the default `bucket` buffer cache made no measurable
difference (4/4 reads each at 2.6 MP, ~35 s to first token). A wasm heap
overrun poisons onnxruntime for the whole Web Worker, so `worker.js` now
answers a GPU failure by starting a fresh Worker that resumes the same lease,
the second time at the model's `fallbackPixels` (1.2 MP). In the buffer-cache
comparison 2 of 22 reads failed this way; none of the 72 in the full run did. transformers.js 4.3.2 is the latest stable;
nothing newer does this for us.

**Eval (run 166, all 80 pages, 2000 px / 2.6 MP / 8192 tokens), cer_w vs 1.2 MP
(run 165) and native Chandra:**

| category | native | 1.2 MP | 2.6 MP |
|---|---|---|---|
| en_handwriting | 0.068–0.072 | 0.103 | 0.079 |
| en_pamphlet | 0.0004 | 0.238 | 0.0003 |
| ar_manuscript | 0.152 | 0.221 | 0.145 |
| ja_woodblock | 0.164 | 0.149 | 0.105 |
| med_latin | 0.155 | 0.162 | 0.105 |
| med_enm | 0.218 | 13.1 (loops) | 0.245 |
| med_greek | 0.592 | 14.9 (loops) | 0.505 |
| ru_print | 0.015 | 0.091 | 0.021 |
| el_print | 0.031 | 0.591 | 0.243 |
| table_es | 0.347 | 0.004 | 0.077 |

The medieval pages that looped at 1.2 MP (~850 s each) read in 70–100 s.
el_print is one page: the dense leaflet (14338316_001) still repeats; the
other 13 average ~0.025. table_es lost a third of one page (8ccffee5_007).
Geniza and Hebrew manuscripts stay far behind native.

**Routing (approved 2026-11-29):** volunteers' browser Chandra 2 at 2.6 MP for
Hebrew print, Chinese tables of contents, woodblock print, Arabic-script
print, typescript, Latin manuscripts, English print, and Greek print that is
polytonic or undated. Handwriting stays native (0.079 vs 0.068, just outside
the bar); Spanish tables stay on LightOn 3 1B.

## Kraken with layout regions; Arabic manuscripts (2026-12-02)

**Kraken reads best on whole pages.** On the 88 pages in Kraken's categories
(Hebrew, Arabic and medieval manuscripts, Hebrew print and typescript),
character-weighted CER:

| | whole page | lines assigned to layout regions | each region read alone |
|---|---|---|---|
| all 88 | **0.154** | 0.192 | 0.244 |
| he_print | **0.038** | 0.132 | 0.244 |
| he_other | **0.109** | 0.180 | 0.308 |
| med_hebrew | **0.105** | 0.184 | 0.238 |
| ar_manuscript, med_latin, med_vern, med_greek | about equal | about equal | slightly worse |

`kraken.js` `recognizeRegions` has both modes (`assign`: one read, lines put
in the region holding their baseline's midpoint; `crop`: each region on a
white strip the page's height, since blla always resizes to 1800 px tall),
benched with `REGIONS=1 KRAKEN_REGIONS=assign|crop` (results
`*_regions1540_kassign_*`, `*_kcrop_*`; not routing evidence). The loss is
worst on Hebrew. The likely cause, not yet confirmed, is order: the browser's layout orders regions left
to right, while blla's own reading order handles right-to-left pages. Crop
mode is also ~5x slower. So routes keep `mode: page`; layout still runs on
Kraken pages, for segmentation alongside the text.

**Arabic manuscripts.** No browser read clears the bar (best native
qwen35-4b>chandra 0.186; Kraken 0.201, browser Chandra 2 0.224), but two
pages decide much of it: Chandra loops on one page each (native on
`faceb2ac_020`, 0.965; browser on `3e4b143a_076`, which runs out of tokens
looping). Without those two, native Chandra 0.162, browser Chandra 2 0.180,
Kraken 0.199. Two fixes came out of this: volunteers' submissions now get
the native pipeline's runaway-repetition trim (it was missing, so browser
loops scored worse than native ones), and browser Chandra 2 has its 15th
page (`faceb2ac_020` had crashed the browser in its first run).

## Chandra's loops and DRY; Arabic-script Kraken models; Indra (2026-12-02)

**Chandra loops greedily, natively and in the browser, on different pages.**
On a Persian grammar's Arabic verb paradigm (`ar_manuscript__3e4b143a_076`,
رمی یرمی رمیاً) the browser q4 build cycles to its 8192-token limit; native
(llama.cpp Q8 and Q4_K_M alike) reads it. On a genealogy
(`ar_manuscript__faceb2ac_020`, "بن محمد بن محمد …") native loops and the
browser doesn't, at 3.0 MP and at the browser's 2.6 MP alike. So it's
neither the image size nor 4-bit weights in general: greedy decoding falls
into text that really repeats, and which pages tip over depends on the
build. The browser's loop is deterministic (same output twice).

- A repetition penalty (1.05, 1.1) doesn't stop it (the text repeats
  legitimately); transformers.js `no_repeat_ngram_size` 30 does, but the
  model dodges the ban with stray letters (0.756 -> 0.59).
- **DRY** (llama.cpp's sampler: a token extending a repeat of L tokens
  loses 0.8 * 1.75^(L - allowed)) fixes both. Natively on ar_manuscript +
  he_print: Arabic manuscripts 0.229 -> 0.166 (allowed length 2) / 0.169
  (allowed length 8), Hebrew print 0.084 unchanged; the loop pages 0.93 ->
  0.21 and 0.97 -> 0.14, every other page within 0.003.
- In the browser (`ocr.js` `dryPenalties`, a logits processor; same speed)
  allowed length 2 garbles repeated Hebrew words (he_print 0.069 -> 0.092:
  הבריטי read as הכריטי, the q4 build's logits are less peaked), allowed
  length 8 doesn't (0.069) and still stops the loop (0.756 -> 0.284). Both
  runtimes use DRY 0.8 on repeats of 8+ tokens (`Models.chandra_dry/0`).

**Arabic-script Kraken recognizers lose to PP-OCRv6 medium**; the Muharaf
segmenter helps it. Native kraken 7.2, the 15 ar_manuscript pages (7 Arabic,
5 Persian, 3 Ottoman), cer_w:

| segmenter + recognizer | all | Arabic | Persian | Ottoman |
|---|---|---|---|---|
| Muharaf seg + PP-OCRv6 medium | **0.198** | **0.177** | **0.238** | **0.184** |
| blla + PP-OCRv6 medium | 0.224 | 0.211 | 0.262 | 0.187 |
| Muharaf seg + Muharaf rec (zenodo 14295489) | 0.290 | 0.265 | 0.367 | 0.219 |
| Muharaf seg + ArMan fine-tune (CC-BY-NC-SA) | 0.364 | 0.299 | 0.459 | 0.378 |
| OpenITI Arabic-script / Persian / Ottoman (printed) | 0.41–0.46 | | | |

**Indra** (datalab-to/indra, 1.25M-parameter CPU pipeline): 334 pages in
40 s on 8 cores, but 7th or worse in most cells (Arabic manuscripts 0.670,
Hebrew manuscripts 0.518, woodblock 0.999); best showing Hebrew print 0.043
(Kraken 0.038). Its weights' license limits commercial use. Not adopted.

**The Muharaf segmenter in the browser** (exported to ONNX like blla: same
architecture, 1200 px input, 9 classes; parity 0.06 max logit difference)
barely helps there: ar_manuscript 0.201 -> 0.199, ar/fa/ur print within
0.008. Natively it took blla's 0.224 to 0.198, but the browser port with
blla already reads 0.201. Not adopted, not published.

**DRY on every eval page** (2026-12-02; native runs 205/206, browser run
225 vs the pre-DRY runs 191 and 203). It fixes the loops (Arabic manuscripts
0.224 -> 0.189 in the browser, 0.207 -> 0.166 natively; Japanese print
natively 0.203 -> 0.097; partial Geniza fragments) but taxes text whose rows
really repeat: browser English tables 0.057 -> 0.126, Chinese tables 0.021 ->
0.075, Chinese tables of contents 0.026 -> 0.052 (natively 0.025 -> 0.058),
Russian print 0.014 -> 0.059. So a route can turn it off (`"dry" => false`
in its read options; the worker passes `dry: false` to `recognize`), and the
pre-DRY 2.6 MP runs are that read's evidence (run 226). The routing review
now weighs both reads per cell: Chandra without DRY is the accurate pick for
tables and tables of contents, though LightOn (within 0.003) stays the
volunteer pick there. Native Chandra keeps DRY everywhere (no native route
reads tables).

## Reading the next page's prerequisites during this page's read (2026-12-06)

Between two reads a worker used to lease the next page, fetch its image,
run layout (WASM, ~1.4 s) and submit, one after the other, with the GPU
idle. Now the next page is leased, fetched and laid out while this one is
read (worker.js `leaseAhead`; a browser may hold 2 leases). Layout runs in
its own thread (layout_worker.js): in the reading worker's thread, WASM
would hold up the reading model's token loop.

`bench/pipeline.mjs`: LightOnOCR-3 1B, WebGPU q4, 12 English print pages at
1540 px, stub coordinator answering images after 1 s and API calls after
0.2 s (measured: IIIF servers 0.6-1.5 s for a reading-size image, the
coordinator ~0.2 s).

| | pages/hour | time between reads | reading (11 pages) |
|---|---|---|---|
| one after the other | 166 | 3.8 s | 196.6 s |
| next page prepared during the read | 197 (+19%) | 0.3 s | 197.7 s |

Same text and same layout regions on all 12 pages; reading isn't slowed by
layout beside it. Region-mode reading and sorting checked end to end. The
gain is the ~3.5 s a page saved, so it's smaller in proportion for slower
reads (Chandra's 1-4 minutes: a few percent).

## Pages too dense for one reading (2026-12-07)

A publisher's catalogue page (three columns of ~100 songs each, every row a
title, keys, compass and singers; 4168×5694) was read whole at 1540 px by
LightOnOCR-3 1B: 451 s, then it hit its 8192-token limit mid-row, with 103
of the page's ~250 "X to Y" compass ranges read. The reading was accepted as
the page's text.

Now a reading that stops at its token limit says so (`truncated` in its
provenance). The coordinator sets it aside, routes the page again with
`read.mode: "tiles"` (`PageRouter.dense/1`), and offers it again. In tiles
mode the worker reads the layout's outermost text regions in order, each
whole, and cuts only a region over (1.25 × 1540)² px² (the catalogue's one
table) into tiles of ~1540 px from a 4608 px image. Tiles are cut where they
split the fewest words, preferring ruled lines (tiles.js). Only a model that
can read regions tiles (LightOn 1B and 4B, Chandra). A cut-off reading in
tiles is taken as it is. `Volunteer.retile_cut_off/0` does the same for
pages finished before this, found by `new_tokens` at the read's limit.

LightOnOCR-3 1B, WebGPU q4, 4096 tokens a tile (`bench_ocr.mjs`, `TILES=1`):

| catalogue page | time | cut off | "X to Y" ranges | order |
|---|---|---|---|---|
| whole page, 8192 tokens | 451 s | yes | 103 | merged three columns into one table |
| page in a 3×3 grid of tiles | 403 s | no | 218 | columns in order; header lines cut in thirds |
| layout regions, the table in 9 tiles | 290 s | no | 241 | title, table column by column, footer |

The eval pages read in tiles mode (none of them is cut off whole, so none
would be routed here) are worse than read whole: English print CER 0.011 →
0.031 (0.346 in a plain grid, which reads a two-column page across both
columns), Spanish tables 0.010-0.285 → 0.028-0.364. Tiles lose a table's
header row and a cell's context. That is the cost of a page too dense to read
whole, and only such a page pays it.
