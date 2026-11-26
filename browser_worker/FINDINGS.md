# Browser worker feasibility spike: findings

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
Elixir reference is `OcrRunner.RouterModel.classify/1` → `results/router_elixir.json`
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
new tokens. CER uses **`OcrRunner.Metrics.score/2`**, the eval metric, via `score.exs`.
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

* Experiment 1: `router.js`, `router.html`, `bench_router.mjs`, `compare_router.mjs`
  (`node compare_router.mjs results/router_browser_*.json`)
* Experiment 2: `ocr.js`, `glm.html`, `bench_ocr.mjs`, `score.exs`
  (`mix run --no-start browser_worker/score.exs browser_worker/results/ocr_*.json`)
* Experiment 3: `index.html`, `worker.js`, `stub.mjs`, `e2e.mjs`
* `serve.mjs`: zero-dependency static server (COOP/COEP headers) with the stub under `/stub/`.
  Usage: `node serve.mjs [port]`, default port 8642.
* `probe_gpu.mjs`: prints the WebGPU adapter for each launch mode
* `results/`: raw JSON for every run (failed runs are suffixed `_FAILED`; `*_probe*` runs used
  capped tokens). In `router_browser_chromium-shell_*` files, "shell" means headless-shell mode.
* `models/` (gitignored, 3.2 GB) and `node_modules/` (gitignored)
