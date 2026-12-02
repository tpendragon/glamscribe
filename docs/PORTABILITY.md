# Portability: ONNX / GGUF / browser / volunteer compute

Research snapshot, **2026-11-26**. The goal is to make the OCR pipeline easy to run anywhere:
ONNX first, then GGUF via llama.cpp, then (long term) volunteer compute in browsers or in a
small downloadable binary, with results published as an open dataset.

Conventions:
* **q4** means a transformers.js `q4f16` ONNX bundle (decoder + embed + vision, summed) or a GGUF
  `Q4_K_M` text model **plus** its mmproj (vision projector), as noted.
* **(unverified)** means I found no primary source or did not test it. All sizes come from HF API
  file listings on 2026-11-26 unless marked otherwise.
* "llama.cpp" means `libmtmd` (llama-server / llama-mtmd-cli) on master as of 2026-11-26
  (release b12780).

## TL;DR

1. **Four of our VLMs share one architecture.** Chandra OCR 2, LightOnOCR-3-4B/0.8B, OvisOCR3 and
   Qwen3.5 0.8B–9B are all `Qwen3_5ForConditionalGeneration` (checked in each `config.json`).
   llama.cpp supports that architecture with vision, and so does transformers.js v4.0+. One
   runtime path therefore covers most of our routing table.
2. **Server runtime: `llama-server` in router mode** (`--models-dir`) can replace Ollama and
   mlx-vlm for every VLM we use except **Nemotron 3.5 Parse**, which llama.cpp doesn't support.
   It's a single prebuilt binary (macOS arm64, Linux CUDA/Vulkan/ROCm/CPU, Windows), has an
   OpenAI-compatible API, and takes `image_url` as a remote URL or base64. **ONNX Runtime** (via
   Ortex from Elixir) covers the small models: the router, the layout detector, RapidOCR/PP-OCR
   and NDL Kotenseki.
3. **Browser-ready today with official transformers.js q4 exports:** GLM-OCR (0.65 GB),
   LightOnOCR-2-1B (0.68 GB), Qwen3.5-0.8B (0.62 GB), Qwen3.5-2B (1.6 GB), Qwen3.5-4B (3.0 GB),
   Gemma 4 E2B (~3.2 GB without audio). Also in the browser: tesseract.js 7, PP-OCRv5 via
   onnxruntime-web, our router, and PP-DocLayoutV3 (community ONNX).
   **Not browser-ready:** Chandra 2, LightOnOCR-3-4B and OvisOCR3 have no official q4 export,
   though the architecture is supported, so we could export them ourselves. Nemotron Parse,
   the Genizah 8B, MinerU, dots and Kraken are not browser-ready either.
4. **Volunteer compute:** I found no production browser-based volunteer ML-inference network.
   The trust toolkit to borrow is BOINC's: replication with a fuzzy quorum (CER agreement),
   known-answer "gold" pages, adaptive replication driven by per-worker reputation, and grouping
   comparisons by backend. A **volunteer binary** (llama-server plus a small worker) is the
   faster path to useful throughput. The browser path suits small models and the router/layout
   stages.

---

## 1. Per-model tables

### 1a. Recognizer VLMs

| model (ours) | HF arch | ONNX | GGUF (+mmproj) | llama.cpp | browser today | q4 size |
|---|---|---|---|---|---|---|
| **Chandra OCR 2** (`chandra2`, `chandra2-page`) `datalab-to/chandra-ocr-2`, ~5B | `qwen3_5` | Only `Prince-1/chandra-ocr-2-onnx`: fp32 split + CUDA, 20 GB, not transformers.js layout. No onnx-community export. | Community only: prithivMLmods, mradermacher (incl. i1), SandLogic. Q4_K_M 3.07 GB + mmproj q8_0 367 MB | **Yes** (Qwen3.5 path, `conversion/qwen3vl.py`) | **No** (needs our own q4f16 export, estimated ~3.5 GB, unverified) | 3.4 GB GGUF |
| **LightOnOCR-3-4B** (`lightonocr3-4b`) Apache-2.0 | `qwen3_5` | None | Community: prithivMLmods, richardyoung, mradermacher i1. Q4_K_M 2.71 GB + mmproj 367 MB (q8) / 672 MB (f16) | **Yes** (Qwen3.5 path; LightOn PRs #20877, #30600 merged) | Space `localellm/WebGPU-lightonocr-3-4b-i1-gguf` exists, presumably wllama (unverified) | 3.1 GB GGUF |
| LightOnOCR-3-0.8B (we have it locally, not evaluated) | `qwen3_5` | None found | Not checked (unverified) | Yes (same arch) | Same as OvisOCR3: export needed | ~0.65 GB est. |
| LightOnOCR-2-1B (reference) | `lightonocr` | **onnx-community/LightOnOCR-2-1B-ONNX**: q4f16 0.68 GB, q4 0.75 GB, fp16 2.3 GB | **ggml-org/LightOnOCR-2-1B-GGUF**: Q8_0 639 MB + mmproj 449 MB | **Yes** | **Yes**, transformers.js v4 (PR #1582) | 0.68 GB ONNX |
| **Nemotron 3.5 Parse** (`nemotron-parse`, `nemotron-page`) 0.63B, OpenMDW-1.1 | `RadioMBartPrefixForCausalLM` | `XDcobra/Nemotron-3.5-Parse-ONNX`: fp16 1.44 GB, int8 753 MB (built for sherpa-onnx, not transformers.js) | `SkyContact/...-GGUF`, which runs only in their SkyVision.cpp, **not** llama.cpp | **No** | **No** (onnxruntime-web on the XDcobra export is plausible, unverified) | 0.75 GB int8 |
| **OvisOCR3** (`ovisocr3`) `ATH-MaaS/OvisOCR3` 0.8B, Apache-2.0 | `qwen3_5` | `multimodal-vision-ai/OvisOCR3-0.8B-WebGPU-ONNX`: fp16 only, 2.5 GB, needs shader-f16, parity-validated per its card. `arlenecc/OvisOCR3-ONNX-int4` is untested. | mradermacher, prithivMLmods: Q4_K_M 529 MB + mmproj q8 116 MB | **Yes** (Qwen3.5 path) | **Plausible**: fp16 bundle today; a q4f16 export would be ~0.62 GB like Qwen3.5-0.8B (unverified) | 0.65 GB GGUF |
| **PaddleOCR-VL 1.6** (`paddleocr-vl`) 0.9B, Apache-2.0 | `paddleocr_vl` | onnx-community has **1.5** only (OpenVINO/NNCF layout, not transformers.js). Community 1.6 exports: iaa2005 q8 1.24 GB, others. | **Official** `PaddlePaddle/PaddleOCR-VL-1.6-GGUF`: 936 MB LLM + 882 MB mmproj, unquantized. mradermacher Q4_K_M 300 MB. | **Yes** (PR #18825) | **No** transformers.js support. `glebkudr/PaddleOCR-VL-1.6-WebGPU` targets a custom engine (unverified). | 1.2 GB (Q4 LLM + f16 mmproj) |
| **GLM-OCR** (`glm-ocr`) 0.9B, MIT | `glm_ocr` | **onnx-community/GLM-OCR-ONNX**: q4f16 0.65 GB, q4 0.74 GB, fp16 2.2 GB | **ggml-org/GLM-OCR-GGUF**: Q8_0 950 MB + mmproj 484 MB. Q4_K_M 549 MB (mradermacher). | **Yes** (PR #19677; an early report said flash-attn must be off, unverified now) | **Yes**, transformers.js v4. A community onnxruntime-web build self-reports ~20 tok/s. | 0.65 GB ONNX |
| **Qwen3.5 0.8B / 2B / 4B / 9B** (Ollama `qwen3.5:*`) Apache-2.0 | `qwen3_5` | **onnx-community/Qwen3.5-{0.8B,2B,4B}-ONNX**: q4f16 0.62 / 1.58 / 3.00 GB. 9B exists only as ORT-GenAI (not browser). | unsloth/bartowski Q4_K_M: 0.53 / 1.28 / 2.74 / 5.68 GB + mmproj f16 0.21 / 0.67 / 0.67 / 0.92 GB | **Yes** (PR #19468, Feb 2026) | **Yes** for 0.8B/2B (Space `webml-community/Qwen3.5-WebGPU`). 4B fits on good GPUs. 9B no. No published tok/s. | 0.62 / 1.58 / 3.0 GB ONNX |
| **Gemma 4 E2B / E4B** Apache-2.0 | `gemma4` | **onnx-community/gemma-4-E{2,4}B-it-ONNX**. E2B q4f16 ≈ 3.4 GB incl. audio; the per-layer embeddings are large. | **ggml-org/gemma-4-E{2,4}B-it-GGUF**: E2B Q4_0 2.84 GB + mmproj 557 MB | **Yes** (listed in docs/multimodal.md) | transformers.js v4.1+ yes (Space `webml-community/Gemma-4-WebGPU`). Google's LiteRT-LM web runtime is **text-only**. | 3.2–3.4 GB |
| **MinerU2.5-Pro-2605** (`mineru`) 1.2B, Apache-2.0 (the 2509 model is AGPL-3.0 per HF metadata) | `qwen2_vl` | `moonbox-dev/...-ONNX`: int4 ~1.1 GB, custom layout | Community: Q4_K_M 398 MB + mmproj q8 709 MB | **Yes** (Qwen2-VL path) | Not verified. Our MinerU route also uses MinerU's own pipeline (layout + post-processing), not just the VLM. | 1.1 GB |
| **Genizah Qwen3-VL-8B** (`genizah-v21b/v22a`) | `qwen3_vl` | None. The onnx-community base is ORT-GenAI int4, 11.8 GB. | **None published.** Convert ourselves (below). Base Q4_K_M 5.03 GB + mmproj 0.75–1.16 GB. | **Yes** (PR #16780) | **No** | ~5.8 GB |
| dots.mocr (evaluated, not routed) | `dots_ocr` 3B | moonbox-dev int8 3.2 GB | Community Q4_K_M 1.12 GB + mmproj 1.34 GB (ggml-org has dots.ocr) | Yes | No | 2.5 GB |

**Converting the Genizah fine-tune.** The published `isaacmg/qwen3-vl-8b-hebrew-v21b-ckpt` is a
LoRA adapter applied to the LM **and the vision tower**.
1. Merge the adapter into the **bf16** Qwen3-VL-8B-Instruct with PEFT `merge_and_unload()`. Don't
   use the bnb-4bit base, and don't start from our MLX 8-bit directory.
2. Run `convert_hf_to_gguf.py merged/ --outtype f16` for the text model.
3. Run `convert_hf_to_gguf.py merged/ --mmproj` for the projector.
4. Run `llama-quantize` to get Q4_K_M or Q8_0.

The mmproj **must** be regenerated from the merge. The stock Qwen mmproj would silently discard
the fine-tuned vision weights. llama.cpp's converters now live in `conversion/*.py`; the old
script name still works (unverified).

### 1b. Classic engines, router, layout

| engine | ONNX | browser today | size | notes |
|---|---|---|---|---|
| **Tesseract 5** (`tesseract`) | n/a | **Yes**: tesseract.js **7.0.0** (WASM, `relaxedsimd` build, 15–35% faster than v6; released Dec 2025, inferred) | a few MB to ~20 MB per traineddata (from memory, unverified) | Same `.traineddata` files, so results should match the server. |
| **RapidOCR / PP-OCRv5–v6** (`rapidocr`) | **Native ONNX** | **Yes**: official `@paddleocr/paddleocr-js` (onnxruntime-web, worker mode) documents PP-OCRv5. Also `ppu-paddle-ocr`. A JS package shipping **v6** is unverified, but custom `inference.onnx` + yml loads. | det + rec ≈ tens of MB | Our classic_server already runs these on ORT. Same files in the browser. |
| **Kraken** (`kraken`) | **No official ONNX.** Kraken 7.0 (2026-03-04) uses safetensors; CoreML is legacy. One third-party conversion exists. | No | — | Stays server-side (Python). Candidate for our own ONNX export (BLLA + recognizer); effort unknown. |
| **NDL Kotenseki OCR-Lite** (`kotenocr`) | **Native ONNX** (RTMDet + PARSeq), CC BY 4.0 | Community web ports exist (`yuta1984/ndlkotenocr-lite-web`, npm `@nakamura196/ndl-koten-ocr-web`); not opened, unverified | ~tens of MB | Good browser candidate for Japanese woodblock pages. |
| **Router** (ours, `router/model/router.onnx`, MobileNetV4-small) | **Native ONNX**, 10 MB | **Yes**: onnxruntime-web WASM EP is enough (12–35 ms CPU natively) | 10 MB | Trivial. |
| **PP-DocLayoutV3** (layout, `model_server/`) | Community: `Bei0001/PP-DocLayoutV3-ONNX` (~142 MB, ~480 ms/page M-series CPU), `phungpx/...` (mask/no-mask, fp16), npm `ppu-doclayout` (130 MB). RapidLayout reports ~1.6% drift vs Paddle. | **Yes** via onnxruntime-web (unverified end-to-end) | 130–142 MB | Our server uses the transformers port. Check that the reading-order head and polygons survive the export (unverified). |
| Surya (backlog) | None found | No | — | — |

---

## 2. Recommended portable stack

### Server (institution or collaborator machine)

| layer | runtime | replaces |
|---|---|---|
| All VLMs except Nemotron | **`llama-server` router mode**: `llama-server --models-dir models/` with one subdirectory per model holding `*.gguf` + `mmproj*.gguf`, `--models-max N`, and `model` chosen per request | Ollama, mlx-vlm (`native/vlm_server/`), the Genizah MLX server |
| Router, layout, RapidOCR, NDL | **ONNX Runtime**: in-process via **Ortex**, or a tiny ORT service | `model_server/` (torch), `classic_server` (keeps ORT) |
| Tesseract | system `tesseract` or tesseract.js | unchanged |
| Kraken, MinerU pipeline, Nemotron | Python services (unchanged) until replaced | — |

Why llama-server:
* Official release binaries ship daily for macOS arm64/x64, Ubuntu CPU/CUDA 12.8 and 13.5/Vulkan/
  ROCm/SYCL/OpenVINO, Windows CPU/CUDA/arm64, and Android. Nothing to install, no Python.
* It's OpenAI-compatible, so `backend: :openai` in `GlamScribe.Models` already speaks it.
  `image_url` accepts remote URLs, so it can fetch IIIF image URLs directly.
* Router mode loads and unloads models on demand, much like Ollama, but with GGUFs we pick
  ourselves. That includes community GGUFs for Chandra / LightOn-3 / Ovis and our converted
  Genizah model.
* `--image-max-tokens` / `--image-min-tokens` control the vision budget on dynamic-resolution
  models. Our current `crop_max` plays the same role.
* `--repeat-penalty` covers our `repetition_penalty: 1.05`.

Things to check when migrating:
* **Confidence escalation** relies on Ollama logprobs (`confidence_threshold: 0.08` on Qwen).
  llama-server documents `n_probs` / `completion_probabilities` on `/completion`. OpenAI-style
  `logprobs`/`top_logprobs` on `/v1/chat/completions` is believed to work but **unverified in
  current docs**; test it first.
* **Quantization changes outputs.** Our evals ran MLX 8-bit / bf16. Start with **Q8_0** for the
  OCR models and re-run `evals/` before dropping to Q4_K_M. Small OCR models (GLM, Ovis, Paddle)
  are cheap at Q8 anyway.
* **Prompt formats:** llama.cpp's docs warn that OCR models need their exact prompt structure.
  See PRs #18825 (PaddleOCR-VL) and #19677 (GLM-OCR). Check that chat templates match what
  mlx-vlm sent; LightOnOCR needs an empty text prompt.
* **Nemotron 3.5 Parse:** no path. Options: keep the mlx-vlm/vLLM service, or re-route
  `printed` (fast) to LightOnOCR-3-4B or a Qwen3.5 tier and accept the speed loss. That needs an
  eval.

### Elixir-native options (researched, not benchmarked)

* **Ortex** (elixir-nx/ortex; bindings to Rust `ort`):
  * Hex latest is **0.1.10 (2024-11-19)**, but the repo is active. Nov 2026 commits allow
    **Nx 1.0** and pin Rust 1.99, because CUDA/TensorRT builds break on Rust ≥1.100 until `ort`
    upgrades.
  * Builds from source and **needs a Rust toolchain**. The README mentions no precompiled NIFs.
  * Execution providers come from ORT: CPU, CoreML, CUDA, TensorRT.
  * Fine for the router, layout and PP-OCR. Expect to depend on a git ref, not Hex, to get
    Nx 1.0 compatibility.
* **Bumblebee 0.8.0** (2026-09-22, Nx 1.0 / Axon 0.9): no vision-language or OCR models (no
  Qwen-VL, Florence, TrOCR, Donut). **Not a path for our VLMs.**
* **EMLX 0.5.0** (2026-09-22): Nx backend on Apple MLX. **Apple Silicon only**, so it doesn't
  help portability. Useful only for Nx/Axon models on Macs.
* **Nx 1.0** released 2026-09-10.

### Browser

| stage | runtime |
|---|---|
| Router, layout (PP-DocLayoutV3), PP-OCR, NDL | **onnxruntime-web** 1.31.x: WASM EP for tiny CNNs, WebGPU EP where available |
| VLM recognizers | **transformers.js v4** (≥4.3 for Safari 26 WebGPU and the external-data download fix; pin the version, since npm may still resolve v3). Models: GLM-OCR, LightOnOCR-2-1B, Qwen3.5-0.8B/2B, and later our own q4f16 exports of OvisOCR3 / LightOnOCR-3 / Chandra 2 |
| Tesseract | tesseract.js 7 |
| GGUF fallback | **wllama v3** (llama.cpp → wasm, built on llama-server's server-context, mtmd vision via `mmprojUrl`). Lets a browser run exactly the GGUF the server runs. WebGPU acceleration and speed are **unverified**; ggml-webgpu is active but has model-specific bugs. |
| Not recommended | WebLLM/MLC (only Phi-3.5-vision among VLMs, slow activity). Google LiteRT-LM web (Gemma 4 text-only on web). |

Browser platform facts (late 2026):
* **WebGPU support**
  * On by default in Chrome/Edge (Windows, macOS, ChromeOS; Android 12+; Linux Intel Gen12+ since
    144 and NVIDIA-on-Wayland since 147).
  * Safari 26 on macOS Tahoe and iOS 26 (not Sequoia).
  * Firefox on Windows (141+) and macOS (147+). Linux and Android are still Nightly or flagged.
  * Source: gpuweb Implementation Status wiki, 2026-10-02.
* **shader-f16:** Chrome 120+ where the hardware supports it. Safari/Firefox unverified. Detect
  with `adapter.features.has('shader-f16')`; fall back from q4f16 to q4, or skip fp16-only
  bundles like the current OvisOCR3 one.
* **Memory**
  * WebGPU defaults are 256 MiB buffer and 128 MiB binding. Request higher; Chrome allows a
    `maxBufferSize` up to 4 GiB on capable adapters.
  * ONNX protobufs are capped at 2 GB, so larger models use external-data shards. Keep each shard
    under 2 GB.
  * Practical reach: **≤ ~1.5 GB of weights for "most laptops", ≤ ~4 GB for gaming/M-series**
    (my estimate).
  * Wasm Memory64 shipped (Chrome 133, Firefox 134), but it's slower. Open Firefox bug:
    `writeBuffer` fails above a 2 GB wasm heap.
* **Model caching**
  * transformers.js uses the Cache API; WebLLM offers cache/IndexedDB/OPFS.
  * Quotas: Chrome ~60% of disk per origin. Firefox best-effort min(10% of disk, 10 GiB), more
    with `persist()`. Safari ~60%, **but evicts script storage after 7 days without user
    interaction** unless the site is installed as a Home Screen/Dock app.
  * Call `navigator.storage.persist()`. Serve versioned, `immutable` URLs (the HF CDN already does).

---

## 3. Which routes can a browser serve today?

From `GlamScribe.PageRouter.choose/2`. "Fast" is the `auto` profile and "acc." is `auto-accurate`.
Every region-mode route also needs **layout in the browser** (PP-DocLayoutV3 ONNX, ~140 MB)
and the router (10 MB). Both are fine.

| route (reason) | fast → acc. pipeline | browser now? | browser-capable substitute | status |
|---|---|---|---|---|
| no text / image only | `none` | **Yes** (router only) | — | ready |
| Hebrew print | `tesseract` → `chandra-page` | **Fast: yes** (tesseract.js `heb`). Acc.: no | — | fast ready |
| CJK | `ovis` | **Partly**: OvisOCR3 fp16 2.5 GB bundle, shader-f16 GPUs only | Our own q4f16 export (~0.65 GB); NDL Kotenseki ONNX for woodblock page mode; PP-OCR `japan`/`chinese_cht` | export needed |
| Arabic-script manuscript | `lighton4b` → `chandra-page` | **No** | Qwen3.5-2B/4B (q4f16 1.6/3.0 GB). Our evals had qwen 4b at ar_manuscript .37 vs LightOn .149, a big quality gap. | needs LightOn-3 export |
| Arabic-script print/typescript | `qwen35-4b>chandra` → `chandra-page` | **First tier yes** (Qwen3.5-4B q4f16, 3 GB). Escalation to Chandra no. | Escalate to server | partial |
| table / TOC | `lighton4b` | **No** | LightOnOCR-2-1B (browser-ready, not evaluated) or LightOn-3-0.8B export | eval needed |
| typewritten | `lighton4b` | **No** | GLM-OCR (en_typescript .044 region mode) or Qwen3.5-2B. Both browser-ready. | **substitute ready** (GLM eval data exists) |
| handwritten modern / mixed form | `lighton4b` → `chandra-page` | **No** | Qwen3.5-4B (en_handwriting .25 region) is far worse than LightOn/Chandra (~.09) | needs LightOn-3 / Chandra export |
| printed | `nemotron-page` → `chandra-page` | **No** (Nemotron has no browser path) | GLM-OCR (en_print .043 region), PP-OCRv5 (es print .05–.09), Qwen3.5-2B | **substitute ready**, eval needed for parity |
| Hebrew manuscript | `genizah-v21b` | **No** (8B) | none | server/binary only |
| fallback | `lighton4b` → `chandra-page` | No | GLM-OCR / Qwen3.5-2B | eval needed |

Summary:
* **Servable in the browser now with known-good quality:** no-text pages, Hebrew print (fast), and
  print/typescript via GLM-OCR or PP-OCR. These are probably the largest share of pages by volume
  (unverified: count route frequencies over the collection with the router).
* **Unlocked by a single export job:** CJK, tables, handwriting and Arabic manuscripts. A
  transformers.js q4f16 export of **OvisOCR3** and **LightOnOCR-3** (and LightOnOCR-3-0.8B),
  using the same exporter onnx-community used for Qwen3.5 (identical architecture), would
  unlock them. LightOn-3-4B would be ~3 GB, so high-end machines only. **Evaluate
  LightOnOCR-3-0.8B first**: if it is close to the 4B, it is the browser workhorse.
* **Server or volunteer-binary only:** Chandra 2 (accurate tier, ~3.4 GB at q4, plus a
  non-commercial-ish license), the Genizah 8B, Kraken, the MinerU pipeline, and Nemotron.

---

## 4. Phased plan toward volunteer compute

### Phase 0: one portable server stack (now)
* Move the VLMs to `llama-server --models-dir`: GLM-OCR, Paddle-VL, Qwen3.5, Ovis, LightOn-3,
  Chandra 2, Genizah (converted). Router and layout move to ONNX Runtime (Ortex or a small ORT
  service).
* Re-run `evals/` per GGUF quant (Q8_0 vs Q4_K_M) and record the results in FINDINGS.md.
* Decide what to do about Nemotron.
* Exit criterion: the whole pipeline runs on Linux+CUDA, macOS and CPU-only with **no Python**,
  except Kraken, MinerU and Tesseract (system package).

### Phase 1: job protocol over IIIF (internal workers first)
Work unit = **one IIIF canvas + one pipeline step**. The server holds the queue (Oban); workers
pull work over HTTPS.

```
POST /api/jobs/lease   {worker_id, capabilities: {runtimes: ["llama-server","ort","transformers.js"],
                        models: ["glm-ocr@q8_0#sha256", ...], vram_gb, webgpu_f16}}
→ {job_id, lease_expires, image: "https://iiif.../full/!2000,2000/0/default.jpg",
   step: "region"|"page", regions: [{id, bbox}], model: "glm-ocr", model_sha256, prompt_sha256,
   params: {max_tokens, temperature: 0, repeat_penalty}, gold: false /* hidden from worker */}
POST /api/jobs/:id/result {text, regions: [{id, text, logprob_low_rate}], runtime, runtime_version,
                           model_sha256, timings, device: {vendor, backend}}
```

* Workers fetch images **directly from the IIIF Image API**: no image hosting cost, and the URL
  is the provenance. IIIF size parameters do the cropping and downscaling server-side
  (`/x,y,w,h/!1600,1600/0/default.jpg`), so region crops cost little bandwidth.
* Leases expire, and expired jobs return to the queue. The result is idempotent per
  `(job_id, worker_id)`.
* Pin everything: model file hash, prompt hash, temperature 0 (greedy), runtime version.

### Phase 2a: volunteer **binary** (authorized collaborators)
This is the simplest thing that gives real throughput, including Chandra-class models.
* Bundle: an official `llama-server` release binary for the platform, plus a small worker that
  leases jobs, ensures the GGUF is downloaded (HF URLs; llama-server can fetch them itself with
  `-hf`), calls `localhost` `/v1/chat/completions`, and posts results. The worker can also run
  ORT models.
* **Worker language options, judged on readability for Elixir/Ruby programmers:**
  1. **Elixir worker packaged with Burrito** (single executable, bundles ERTS):
     * Burrito 1.6.0 shipped 2026-07-24, but its README says the **repo will be archived on
       2026-11-30**. Treat it as frozen; fork it or plan an alternative.
     * NIFs are recompiled per target. Ortex needs Rust cross-compilation, which is painful. So
       either keep ORT out of the binary or use a pure HTTP-to-llama-server worker.
     * macOS needs code signing or a Gatekeeper exemption.
  2. **Elixir `mix release` tarballs per platform** plus the llama-server binary. Less magic,
     more files, no Burrito dependency.
  3. **Hybrid:** the volunteer runs `llama-server` locally and opens our web page. The page
     leases jobs and calls `http://localhost:8080`. Zero code to install beyond llama-server.
     Needs CORS and a browser mixed-content/Private Network Access allowance (unverified).
* Trust: collaborators are authenticated (API token per person). Use spot-check gold pages and
  sample 5–10% of results for re-run on trusted nodes.

### Phase 2b: browser workers (authorized, then anonymous)
* A "Contribute" page in the Phoenix app. A LiveView or channel hands out leases. A colocated JS
  hook runs onnxruntime-web / transformers.js in a **Web Worker** and posts results back over
  the channel.
* Capability probe on load: WebGPU present, `shader-f16`, adapter limits, storage quota,
  `persist()` granted. Assign models accordingly:
  * router/layout/PP-OCR for anyone
  * GLM-OCR / Qwen3.5-0.8B for ~1 GB GPUs
  * Qwen3.5-4B / LightOn-3 export for ≥4 GB
* Download once, cache with the Cache API, and show a download size and opt-in before fetching
  anything over ~100 MB.
* Throughput expectations are **unknown**: I found no published tok/s for small VLMs in browsers.
  Benchmark GLM-OCR and Qwen3.5-0.8B in our own page before promising anything.

### Trust model (both worker kinds)
Borrowed from BOINC (job replication, adaptive replication, homogeneous redundancy):
1. **Replication with a fuzzy quorum.**
   * Each unit goes to 2 independent workers. Accept when their CER agreement is ≤ ~2–5%. On
     disagreement, send it to a third worker or a trusted node.
   * Bitwise comparison won't work, because GPU and WebGPU outputs are not deterministic across
     vendors or batch sizes.
   * This reuses our `GlamScribe.Metrics` CER code and echoes the Genizah "two-reader consensus".
2. **Gold pages.** Seed units with known GT (our `evals/` pages and adjudicated pages). The worker
   cannot tell them apart. Below-threshold workers get quarantined.
3. **Reputation plus adaptive replication.** Workers with long validated streaks get
   probabilistic replication (e.g. 10%), which moves overhead from 2× toward ~1.1×. New and
   anonymous workers always get replicated.
4. **Homogeneous comparisons.** Compare results within the same model hash and runtime class
   (e.g. llama.cpp-CUDA vs WebGPU) when setting thresholds. Record vendor and backend with every
   result.
5. **Server-side re-verification of a sample.** Re-run a sample on trusted nodes. TOPLOC-style
   activation hashing (Prime Intellect, ICML 2025) is the research option for cheap verification
   via prefill, but it needs model internals (vLLM/SGLang), so it isn't usable in browsers or
   llama.cpp today. zkML/opML are far too expensive.
6. **Anonymous phase extras.**
   * Rate limits and proof-of-work-free throttling per IP/session. Never give anonymous workers
     a gold-vs-real signal.
   * Results from anonymous-only quorums are marked lower-trust in the dataset until a trusted
     node or an authenticated worker confirms them.
   * Prompt-injection on the page image is irrelevant to correctness (the quorum handles it), but
     sanitize text before rendering it.

Nobody runs this today: I found no production browser volunteer-inference network. Closest
are a 2026 TU Wien thesis (ORT-Web WebGPU distributed LLM), MLitB (2014), and native GPU swarms
(Petals, Parallax, Gensyn, Nous Psyche). Crowd-transcription projects (FromThePage "AI Drafts",
Zooniverse, LoC By the People, Wikisource OCR) run ML server-side and use humans for correction.
Human correction is a natural Phase 3 layer on top of our machine quorum.

### Phase 3: dataset publishing
* **Primary format: per-page records in Parquet** (HF dataset, sharded by collection). One row
  per canvas:
  ```json
  {"page_id": "<manifest>#<canvas>", "manifest": "https://.../manifest", "canvas": "https://.../canvas/p1",
   "image_service": "https://iiif.../image/abc", "width": 3000, "height": 4000,
   "language_catalog": ["ara"], "route": {"pipeline": "lighton4b", "reason": "Arabic-script manuscript",
   "router_version": "mnv4-2026-11-26"},
   "text": "...", "regions": [{"bbox": [x1,y1,x2,y2], "label": "text", "order": 0, "text": "...",
   "model": "lightonocr3-4b@Q8_0#sha256", "low_rate": 0.02, "flags": []}],
   "provenance": {"workers": 2, "agreement_cer": 0.011, "verified_by": "quorum|trusted|gold",
   "runtimes": ["llama.cpp b12780 cuda", "transformers.js 4.3.2 webgpu"], "created": "2026-..."},
   "license": "..."}
  ```
* **Interop exports:**
  * a IIIF Presentation 3 `AnnotationPage` per canvas: `motivation: "supplementing"`,
    `TextualBody`, target `canvas#xywh=...`, `textGranularity` from the IIIF Text Granularity
    extension (`block`/`line`), and W3C Web Annotation `generator`/`creator`/`created` for
    provenance
  * ALTO XML for library systems
  * PAGE XML for Transkribus/eScriptorium round-tripping
* **Dataset card:** YAML license and configs per collection. Note the routing and model mix and
  the known failure modes (loops, canonical interpolation; see FINDINGS.md). The Hub serves
  Croissant metadata automatically; Croissant 1.1 (Feb 2026) adds provenance fields.
* **Precedents:**
  * allenai/olmOCR-mix (Parquet, ODC-BY)
  * HuggingFaceFW/finepdfs (VLM-OCR'd text, no boxes)
  * PleIAs/common_corpus (OpenCulture)
  * None of these publish **region-level boxes plus provenance**, so a regions+IIIF dataset would
    be distinctive.
* **Licensing:**
  * Text derived from public-domain images is generally publishable.
  * Check model licenses for output restrictions. Chandra 2's modified OpenRAIL-M restricts
    competitive commercial use. Gemma's terms changed to Apache-2.0 for Gemma 4 (per HF
    metadata). Check before tagging the dataset license.

---

## 5. Open questions / to verify next
* Logprobs on llama-server `/v1/chat/completions` (needed for Qwen confidence escalation).
* GGUF quant vs MLX 8-bit CER parity on our eval set (Q8_0 and Q4_K_M).
* LightOnOCR-3-0.8B quality vs 4B (decides the browser workhorse).
* A transformers.js export of OvisOCR3 / LightOn-3 (Qwen3.5 arch): does onnx-community's exporter
  run unchanged?
* Browser tok/s for GLM-OCR and Qwen3.5-0.8B on M-series, Intel iGPU and Android.
* wllama WebGPU acceleration and mtmd model coverage.
* shader-f16 on Safari 26 and Firefox.
* The PP-DocLayoutV3 ONNX reading-order head.
* Route frequency over the collection: what share of pages are browser-servable today.
* Burrito after its 2026-11-30 archive date: fork, or switch to plain `mix release`.

## Sources (accessed 2026-11-26)
* llama.cpp: releases (b12780), `docs/multimodal.md`, `tools/server/README.md` (router mode,
  `--models-dir`, `n_probs`, `--image-max-tokens`), `tools/mtmd/models/*.cpp`; PRs #16780
  (Qwen3-VL), #18825 (PaddleOCR-VL), #19677 (GLM-OCR), #17575 (dots.ocr), #19468 (Qwen3.5),
  #21309 (Gemma 4)
* HF model repos and configs: datalab-to/chandra-ocr-2, lightonai/LightOnOCR-3-4B,
  lightonai/LightOnOCR-2-1B, ggml-org/LightOnOCR-2-1B-GGUF, onnx-community/LightOnOCR-2-1B-ONNX,
  nvidia/Nemotron-3.5-Parse, ATH-MaaS/OvisOCR3, multimodal-vision-ai/OvisOCR3-0.8B-WebGPU-ONNX,
  PaddlePaddle/PaddleOCR-VL-1.6-GGUF, zai-org/GLM-OCR, ggml-org/GLM-OCR-GGUF,
  onnx-community/GLM-OCR-ONNX, onnx-community/Qwen3.5-{0.8B,2B,4B}-ONNX, unsloth/Qwen3.5-*-GGUF,
  onnx-community/gemma-4-E2B-it-ONNX, ggml-org/gemma-4-E2B-it-GGUF,
  Qwen/Qwen3-VL-8B-Instruct-GGUF, isaacmg/qwen3-vl-8b-hebrew-v21b-ckpt,
  opendatalab/MinerU2.5-Pro-2605
* transformers.js releases (v4.0.0 2026-03-30 … v4.3.2 2026-10-28); onnxruntime-web 1.31.1 (npm);
  wllama v3 guide (unpkg @wllama/wllama@3.6.1); tesseract.js releases (7.0.0);
  paddleocr.ai browser deployment docs; kraken.re 7.0 migration notes; ndl-lab/ndlkotenocr-lite
* gpuweb Implementation Status wiki (2026-10-02); WebKit Safari 26.1 notes; MDN storage quotas;
  developer.chrome.com/docs/ai/cache-models; caniuse wasm-memory64; Bugzilla 2022805
* BOINC wiki (Job replication); Thinking Machines "Defeating nondeterminism" (2025-09);
  TOPLOC (PMLR v267); Microsoft "Llamas on the Web" (arXiv 2605.20706)
* Hex: ortex 0.1.10, burrito 1.6.0, emlx 0.5.0, bumblebee 0.8.0, nx 1.0.0; GitHub
  elixir-nx/ortex commits (2026-11-09), burrito-elixir/burrito README (archive notice)
* IIIF Text Granularity extension; Croissant 1.1 (MLCommons, 2026-02); allenai/olmOCR-mix-1025,
  HuggingFaceFW/finepdfs
