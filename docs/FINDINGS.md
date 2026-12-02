# Findings log

Eval set: 12 pages, 2 each of en_typescript, en_print, en_handwriting,
ru_print, ja_woodblock, ar_manuscript (`evals/`). Headline metric: `cer_w`
(character-weighted CER). Timings on an M1 Ultra are noisy because several
experiments shared the GPU.

## 2026-11-25

### Whole page vs layout regions (GLM-OCR 0.9B)
| category | whole page | layout regions |
|---|---|---|
| en_print | 0.093 | 0.043 |
| en_typescript | 0.105 | 0.044 |
| en_handwriting | 0.39 | 0.27 |

* Whole-page decoding with small models **loops** on typewriter strike-outs
  ("xxxx…", 12k tokens). Region crops + token caps + repetition detection
  contain the damage to a single block.
* Whole page also **drops** mastheads and marginal autographs.
* PP-DocLayoutV3 emits **container boxes** around lists *and* the items →
  text transcribed twice (CER 0.99 with bag-of-words F1 0.67). Fixed with
  `GlamScribe.Regions.dedupe/1`.
* The layout model misses some faint/diagonal handwriting (license transfer
  note, "No. 318") and sometimes labels illustrations as `text` (ja 030).

### Model comparison, layout regions (cer_w)
| category | GLM-OCR 0.9B | Qwen3.5 4B | Qwen3.5 9B |
|---|---|---|---|
| en_print | 0.043 | 0.044 | – |
| en_typescript | 0.044 | 0.049 | – |
| en_handwriting | 0.27 | 0.25 | 0.24 |
| ru_print | 0.098 | 0.078 | 0.069 |
| ja_woodblock | 0.47 | 0.34 | 0.33 |
| ar_manuscript | 0.98 | 0.37 | 0.34 |

Qwen2.5-VL (7B/32B) was tried whole-page early on and dropped (old; the 32B
hallucinated a paragraph on a near-blank page).

### Confidence as an escalation signal
Token logprobs are available from Ollama (`logprobs: true`). Per page,
share of tokens with p < 0.5 ("low_rate"):
* **GLM-OCR is miscalibrated**: confidently wrong on Arabic (low_rate 0.005,
  CER 0.98) and on Japanese; least confident on Russian, which it reads well.
* **Qwen3.5-4B is well calibrated**: all good pages (CER ≤ 0.13) have
  low_rate ≤ 0.035; all bad pages ≥ 0.13. → `confidence_threshold: 0.08`
  on Qwen models; `:low_confidence` flag escalates a region.
* Model-free flags still matter for GLM: `:repetition`, `:truncated`,
  `:wrong_script`, `:sparse` (big text block, almost no output).

### Bigger tiers (mlx-vlm, whole page, eyeballed by subagent)
* **Chandra OCR 2** (8-bit MLX): best quality overall — very good
  handwriting, good Russian/Japanese, fair–good Arabic; ~20 s/page; HTML
  output with 0–1000 bboxes. License: OpenRAIL-M variant — needs review
  before production use at a large institution.
* **dots.mocr**: decent English, poor Arabic, **loops on Russian** dot
  leaders; slow at full resolution.
* **PaddleOCR-VL 1.6**: fast, fine on crops of print, weak on handwriting /
  Russian / Arabic whole pages.

### Japanese woodblock (kanshi in running script)
* Qwen converts traditional → simplified (咏/绍/关) and reads seals; prompt
  now asks to keep original forms and skip seals.
* NDL Kotenseki OCR-Lite: very fast (CPU, ~0.5 s/page), good character
  reading, but reads seals/illustration noise as text and modernizes some
  forms. Works only in **page mode** (its own line detector) — on layout
  crops it read the illustration as text (CER 0.96).
* Ground-truth convention fixed: title and author share column 1, so
  reading order is title / author / poem / signature.
* CER for CJK now ignores whitespace (line breaks fall anywhere).

## Future work: cross-page strategies (user interest, 2026-11-25)
1. Item-level routing — classify a sample of pages, pick one pipeline per item; override outliers (blank, plates).
2. Repeated furniture — running heads/footers/page numbers recur; tag as furniture; use expected page-number sequences to fix misreads.
3. Item vocabulary — high-confidence pages' names/places/terms guide correction of low-confidence pages (lexicon-constrained pass or LLM post-correction with item context).
4. Continuity context — feed the previous page's last lines to the VLM (cross-page hyphenation, continued articles).
5. Per-scribe adaptation — LoRA self-training on an item's own high-confidence pages (or a few hand-corrected ones) for long single-hand manuscripts.
6. Template reuse — forms/ledgers/statistical series share layout; reuse column structure (helps tables).
7. TOC validation — cross-check extracted TOC entries/page numbers against headings actually found in the item.

## Coverage gap on forms/marginalia (2026-11-25)
* Frontier-model transcription of the 1865 license (adjudicated) scores CER 0.044 vs our
  ~0.23 for every local model → the loss is mostly **layout coverage** (PP-DocLayoutV3 misses
  the vertical purple transfer endorsement, "No. 318", "Depty"), not recognition.
* Adjudication also showed the frontier model confabulates (Sept. vs October, "Illawara" vs
  Wilsons Point, wrong stamp type) — frontier output is not ground truth without review.
  Our GT had 2 errors too (348→318, Nelsons→Wilsons Point); fixed.
* Tried a detector-based coverage pass (RapidOCR/PP-OCRv6 det on 0°/90°/270° renditions via
  IIIF rotation): it does not find light purple ink written over print. Next: page-mode VLM
  residual pass ("transcribe text not in this list") or whole-page Chandra for form-like pages.

## More engines (subagent evals, full pages, 22–32 pages)
| engine | notes |
|---|---|
| RapidOCR (PP-OCRv6 det + v6/v5 rec, ONNX, CPU) | ~3 s/page; mean CER .31; es pamphlet .05, es ephemera .09, ru .08, ja woodblock .16; weak on handwriting/Arabic; ~80 MB runtime (vs ~1 GB paddle) |
| PP-OCRv6 via paddle | same models, ~7× slower on Mac |
| Tesseract 5 | only competitive on clean English print |
| Apple Vision (Mac only) | fast, decent Arabic/Urdu page CER (.32/.34); not deployable in containers |
| MinerU2.5-Pro-2605 1.2B | best page engine of the pipelines: es pamphlet .007, mean .31, ~22 s/page; needed repetition guards on Russian |
| Docling standard | ~4 s/page, Latin/Cyrillic print ok; uses Apple Vision OCR on Mac |
| granite-docling-258M | loops/hallucinates on dense or non-Latin pages — dropped |
| OvisOCR3 0.8B (Oct 2026) | crops excellent (en handwriting crop .043, poster crop .000); loops on some full pages → rep. penalty 1.05 |
| LightOnOCR-3-4B (Oct 2026) | strongest single model: ar .149, ru .028, zh TOC .017 (13/13 entries, clean HTML table) |
| Nemotron 3.5 Parse 0.63B (Oct 2026) | ~3× faster than LightOn, good boxes; weak handwriting/Arabic/CJK; never emits TOC tables |
| Gemma 4 E2B/E4B (Apr 2026) | queued |

## External: Cairo Genizah AI (Godfried, 5 Oct 2026; thanks to Princeton Geniza Project)
Source: https://cairogenizah.ai/blog/transcribing-the-cairo-genizah-with-multimodal-ai
* Released: Qwen3-VL 8B Hebrew fine-tunes (isaacmg/qwen3-vl-8b-hebrew-v21b-ckpt religious,
  v22a-ckpt documentary pilot), Kraken Genizah segmenter, datasets, code (AIStream-Peelout/genizah_search).
* LM-only LoRA sufficed for printed Talmud; damaged manuscripts needed **LoRA on the vision tower**
  too (v19+) to beat Kraken. → our fine-tuning plan for medieval/Arabic should include the vision tower.
* Failure taxonomy: abstention, loop collapse, defensive hallucination, **canonical interpolation**
  (filling in the expected formula instead of what's written). Matches our frontier-model license errors.
* **Two-reader consensus**: Kraken + VLM run independently; lines where both agree are trusted
  (~16% of Genizah lines). → idea for us: agreement between two cheap independent readers (e.g.
  RapidOCR + GLM/Qwen per region) as a confidence signal for escalation, independent of logprob
  calibration (GLM's logprobs are miscalibrated).
* Metrics: n-gram precision (order-free), substantive-reading rate (attempt vs abstain/loop/
  hallucinate), aligned P/R/F1 (order-aware) — parallels our cer_ro / order_tau.
* Best fine-tuned model still ~16% CER on Genizah; data mixtures matter (Judeo-Arabic helps
  documents, hurts religious texts) → they route fragment types to different checkpoints.

## Layout/text-detection limits (backlog: try other segmenters)
* es_ephemera__42d901a6_000 (anarchist flyer): PP-DocLayoutV3 misses the big stylized headline
  "BASTA de MENTIRA ELECTORAL" → every region model scores exactly CER 0.299 (the missing
  headline); RapidOCR's own text detector (page mode) does best (0.195).
* Same class as the license endorsement: decorative/stylized or rotated text.
* To try: other segmenters/detectors (Surya layout + det, DocLayout-YOLO, PP-OCRv6 det as a
  region-proposal union with layout boxes, dots.mocr / MinerU layout, Kraken BLLA for
  manuscripts) and a "union" strategy: layout regions ∪ uncovered text-detector boxes.
* Nemotron region-mode zeros were a serving bug (mlx-vlm batching mixed-size images → HTTP 500),
  not model quality; fixed with per-model concurrency 1. Runs 41/43 invalidated.

## Backlog: dense text (user, 2026-11-25)
* Thomas's Massachusetts Spy (Worcester), 1781 newspaper (Omega Project; Figgy d96b43d2-b802-4ca6-bf1c-41690bb5cbc3):
  dense multi-column 18th-c. letterpress (long s, ligatures, tiny type). Newspapers ≈ 1.8k items.
* Issues to test: column segmentation + reading order across 3–4 columns, crop resolution
  (1600 px crop cap may be too small for tiny type — consider 2400+ or tiling), long-s
  normalization policy in GT (keep ſ diplomatic vs modernize), throughput on ~5–10k chars/page.
* Eval approach: transcribing a full page is very expensive; GT one or two full columns and
  score with a column-restricted variant (region-limited eval) or a crop-page entry.

## Frontier reference: Gemini 4 Argon (Vertex AI, 2026-11-25)
Whole page, temperature 0, diplomatic prompt. 50 pages for **$0.51** (~$0.01/page, ~1.2k image
tokens/page — default media resolution; high-res run is a cheap follow-up). cer_w **0.071** overall.
| category | Gemini | best local |
|---|---|---|
| en_handwriting (8) | 0.026 | 0.091 LightOnOCR-3-4B |
| ru_print | 0.009 | ~0.07 |
| ja_woodblock | 0.030 | 0.13 Chandra |
| ur_print | 0.034 | 0.052 qwen4b>chandra |
| ar_manuscript | 0.128 | 0.23 |
| med_latin (dipl.) | 0.091 | Kraken ~0.09–0.14 |
| geniza | **0.70** | 0.21–0.47 Genizah-Qwen |
| es_poster | 0.45 strict / 0.12 reordered | layout-order issue |
* Many clean-print pages match GT character-for-character; disagreements on easy pages now make
  our GT the prime suspect → structured adjudication (evals/adjudication/*.md) with the image as
  the only authority.
* Weak on Cairo Geniza documentary hands — general frontier models don't transfer there.

## Router (2026-11-26)
Classifier: MobileNetV4-small (2.5M params, 10 MB ONNX, 12–35 ms/page CPU), distilled from
qwen3.5:9b teacher labels on 1,825 stratified collection pages (router/README.md). Eval-page
accuracy: has_text .97, material .90, layout .90, orientation .86, **script .725 (weak)** →
script comes from catalog language first; classifier only as fallback. Orientation not trusted
for Hebrew (upright Hebrew predicted 180°).

End-to-end, all 50 eval pages (cer_w; excl. Geniza in parentheses):
| pipeline | cer_w | s/page |
|---|---|---|
| Gemini 4 Argon ultra-high (frontier, cloud) | 0.065 (0.034) | 17 |
| **auto-accurate** (routed, local) | **0.084 (0.055)** | 22.6 |
| chandra whole page (best single local) | 0.104 (0.070) | 26.4 |
| **auto** (routed, fast) | **0.120 (0.094)** | 14.4 |
| auto v1 (first routing table) | 0.184 | 42.8 |
v1→v2 fixes: noisy "complex" layout no longer sends print to region-mode Nemotron; Arabic-script
non-manuscripts → qwen4b>chandra; Hebrew print → Tesseract (was 600+ s/page via 8B swap);
LightOnOCR figure descriptions stripped.
Open: upside-down Hebrew pages (rotation disabled for Hebrew), stylized/rotated text coverage,
Geniza still 0.6+ for everything local; Kraken medieval run incomplete.

## Portability: GGUF/llama.cpp and ONNX (2026-11-26)

Goal: one Elixir app + one `llama-server` binary, no Python services, and a
path to volunteer browsers. Details: `docs/PORTABILITY.md`, `browser_worker/FINDINGS.md`.

**llama.cpp GGUF vs native (MLX) on the 50-page set** (cer_w; GPU shared with
the worker queue, so s/page is noisy). `geniza_partial` is one near-empty page
where any runaway output dominates the weighted mean, so it's shown separately.

| pipeline (run) | cer_w all | excl. geniza_partial | excl. all Genizah | s/page |
|---|---|---|---|---|
| chandra page, MLX 8-bit (73) | 0.104 | 0.095 | 0.070 | 26.4 |
| **chandra page, GGUF Q8_0 + f16 mmproj (87)** | 0.116 | **0.083** | **0.058** | 28.8 |
| lighton4b, MLX 8-bit (72) | 0.246 | 0.148 | 0.122 | 17.9 |
| lighton4b, GGUF Q8_0 + bf16 mmproj (90, ONNX layout) | 0.150 | 0.142 | 0.116 | 27.6 |
| auto-accurate (76) | 0.084 | 0.073 | 0.056 | 22.6 |

Second batch (cer_w excl. geniza_partial / excl. all Genizah / s/page):

| pipeline (run) | excl. geniza_partial | excl. all Genizah | s/page |
|---|---|---|---|
| chandra page, GGUF Q8_0 (87) | 0.083 | 0.058 | 27.3 |
| **chandra page, GGUF Q4_K_M (93)** | **0.084** | **0.059** | **17.8** |
| lighton4b, GGUF Q8_0 (90) | 0.142 | 0.116 | 25.0 |
| lighton4b, GGUF Q4_K_M (95) | 0.157 | 0.132 | 16.6 |
| ovis, MLX (70) | 0.199 | 0.175 | 10.7 |
| ovis, GGUF f16 (97) | 0.200 | 0.176 | 6.4 |
| qwen35-4b, MLX (83) | 0.223 | 0.171 | 14.7 |
| qwen35-4b, GGUF Q8_0 (98) | 0.172 | 0.147 | 35.5 |
| qwen35-4b-gguf>chandra-gguf (100) | 0.128 | 0.102 | 38.9 |
| (ref) auto (75) | 0.110 | 0.094 | 12.9 |
| lighton4b, GGUF Q8_0, Python layout (101) | 0.142 | 0.117 | 9.6 |
| glm, MLX (86) | 0.260 | 0.238 | 21.8 |
| glm, GGUF f16 (102) | 0.271 | 0.248 | 7.4 |
| auto-accurate, native (76) | 0.073 | 0.056 | 21.3 |
| **auto-accurate, SIMPLE STACK (103)** | **0.075** | **0.057** | 21.7 |

Run 103 is the headline: `OCR_RUNTIME=gguf OCR_LAYOUT_BACKEND=ortex`, so the
router and layout ran as ONNX inside the BEAM, and every page except the 4 Genizah
pages went to llama-server (chandra Q8 ×39, ovis ×4, lighton Q8 ×3). Accuracy
matches the native stack (0.075 vs 0.073) at the same speed. Run 101 confirms
the Ortex layout (90) and the Python layout (101) give the same LightOn result.

Takeaways: **Chandra Q4_K_M is the volunteer default** (3.1 GB vs 5.2 GB, no
measurable accuracy loss). LightOn loses ~1.5 pts at Q4, so keep Q8. Ovis GGUF
matches MLX. Qwen 4B GGUF is *more* accurate than MLX, again consistent with the
unquantized projector, but slower here (shared GPU, and llama.cpp re-encodes
the image for each escalation). Native backfill for reference: qwen35-9b
0.171/0.125, qwen38 0.229/0.118, qwen35-2b 0.349/0.143.

GGUF Q8 is as good as or better than MLX on nearly every category (Chandra:
ar_manuscript .123 vs .171, med_greek .468 vs .608, table_es .026 vs .090).
Likely cause: the MLX conversions quantize the vision tower; the GGUF keeps
the projector at f16/bf16. Run 90 also used the new in-process ONNX layout,
so that path is validated end to end.

Gotchas: Qwen3.5-family chat templates open a `<think>` block, so llama-server
returns the transcription as `reasoning_content` (run 85, all pages empty).
Fixed with `chat-template-kwargs = {"enable_thinking": false}` in
`native/llama/models.ini`; the recognizer now errors on this instead of scoring
blank pages. llama-server returns OpenAI-style token logprobs, so Qwen's
confidence escalation carries over.

**ONNX in Elixir (Ortex)**: router 50/50 decisions identical to the Python
service (~24 ms/page); PP-DocLayoutV3 426/426 regions matched, labels 425/426,
≤8 px drift, ~0.8 s/page CPU vs 0.26 s MPS.

**Browser (WebGPU, transformers.js 4.3.2)**: router identical on 50/50 pages.
GLM-OCR q4f16 (653 MB) ran as a real volunteer against the Phoenix coordinator:
12 hidden gold pages, mean CER 0.131 (median ~0.06), ~15 s/page; the worst
page (es_pamphlet two-column, 0.76) dominates the mean. WASM-only browsers
are too slow to be useful.

**Classic ONNX**: RapidOCR (PP-OCR ONNX, CPU) 3.5 s/page with en .043,
en_pamphlet .006, es_ephemera .020 — a candidate fully-ONNX print route.

**Browser model on the full set** (LightOn 1B, WebGPU, `browser_worker/FINDINGS.md`): within
0.01 cer_w of Chandra only on English print (0.023 vs 0.014; pamphlets 0.002 vs 0.000), at
~8-14 s/page. Collaborative routing (`:volunteer` profile) sends English print to browsers and
everything else to the most accurate model; pages wait for a worker hosting that exact model.
