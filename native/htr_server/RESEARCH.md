# Local HTR for medieval manuscripts: research notes (2026-11-25)

**Scope.** Latin bookhands (Caroline, Gothic textualis, cursiva), medieval vernaculars, medieval Greek and medieval Hebrew. The target is local inference for the glam_scribe pipeline.

**How to read the labels.**
- *Verified* means it was read on the primary page: a Zenodo record, a HF card, an arXiv abstract or the kraken changelog. Records listed by `kraken list` / `kraken show` were also checked directly.
- *Unverified* means it came from a search snippet, a secondary page or memory.
- The PDFs of the CATMuS ICDAR-2024 paper and the LT4HALA-2026 Greek paper could not be read. Their numbers are unverified.

## TL;DR

1. **Best runnable specialist today:** Kraken 7.x, using BLLA baseline segmentation and the **CATMuS-Medieval** recognition model. Version 1.6.2 is the latest, from 2026-07; its file is still named `catmus-medieval-1.6.0.mlmodel`.
   - It is fast on CPU: about 12–15 s per 2000-px page on an M1 Ultra, mostly segmentation.
   - It is graphemic: abbreviations are kept unexpanded, in CATMuS/MUFI style, Unicode NFD.
   - Our 2 Latin pages: CER about 9–14% against the diplomatic GT and 15–20% against the expanded GT (see "Measured" below).
2. **Hebrew:** BiblIA_01 (Kraken, 2021) is the off-the-shelf option. **Greek:** a BBAW "greek_minuscule_s9-12" preview model (2025) and a Pal. gr. 23 fine-tune. Both are exposed in the service as `kraken:hebrew`, `kraken:greek` and `kraken:greek-meleagre`.
3. **General VLMs on medieval hands** are poor to unusable zero-shot in the published evals:
   - Claude Sonnet 4.5 refused and GPT-5.1 refused or hallucinated on English legal cursiva. Gemini 3 Pro was the only usable one but hallucinated lines (arXiv 2605.00977).
   - They also "over-historicise" or normalise (arXiv 2510.06743, 2607.21617).
   - **I found no published CER for Chandra OCR 2, Qwen3.5 or Qwen3-VL zero-shot on CATMuS, or for medieval Greek or Hebrew.**
4. **CATMuS-fine-tuned VLMs exist and are the most promising direction:**
   - **MEDUSA 0.2** (ENC-PSL, 4B/9B, tagged qwen3_5, line-level, CATMuS conventions, CC-BY). Its CER is not on the card.
   - **LightOnOCR-2-1B-catmus-textualis:** 5.37% CER on 50 lines, self-reported.
   - Fine-tuning a ≤2B VLM on CATMuS lines is feasible. On a cloud GPU it takes about 2–6 GPU-hours. On Apple Silicon with `mlx_vlm.train` it is slower but possible on a subset. See the plan at the end.

## 1. Kraken and CATMuS

**Kraken releases** (PyPI dates, verified). Changelog: https://kraken.re/7.0/changelog.html

- **6.0** (2025-08/09):
  - HTRMoPo model-repository metadata.
  - Global `--device`/`--precision` options.
- **7.0** (2026-04-02):
  - safetensors becomes the default weight format. CoreML `.mlmodel` loading is kept for legacy models, which still covers most medieval models.
  - New `kraken.tasks` API: `SegmentationTaskModel` and `RecognitionTaskModel`.
  - Lightning Fabric inference.
  - Plugin system for external layout, recognition and reading-order models, such as D-FINE and Orli.
  - Python 3.10–3.13.
- **7.1** (2026-08):
  - **PP-OCRv6-based recognition architecture** with multilingual base models (Zenodo 21788403/05/10).
  - The card for the medium model (verified) reports in-domain CER: Latin 6.45%, Ancient Greek 7.21%, Hebrew 5.06%, Middle French 3.41%.
  - The card warns that it "may resolve abbreviations … unpredictably", because it was trained on mixed CATMuS and TRIDIS conventions. It is meant for fine-tuning.
- **7.2** (2026-11-20):
  - New default BLLA, retrained on 11.2k pages (Zenodo 22879549).
  - Faster polygonization.
- **Used here:** kraken 7.1.1, pinned to avoid a 5-day-old release. 7.1.1 does *not* bundle the new BLLA, so the service downloads 22879549 separately and uses it by default (`seg=general`).
- **API gotchas on macOS:**
  - Lightning `CPUAccelerator` needs `device=1`, not `'cpu'`.
  - `num_line_workers>0` spawns a multiprocessing pool that hung in a plain script. The service uses 0.

**CATMuS-Medieval models** (Zenodo concept DOI 10.5281/zenodo.10066218):

| version | record | date | notes |
|---|---|---|---|
| 1.5.0 | 12743230 | 2024-07 | CER 5.70 in metadata (in-domain test) |
| 1.6.0 | 15030337 | 2025-03 | "strictly graphematic, no abbreviations resolved", NFD |
| **1.6.2** | **21488839** | 2026-07 | same filename `catmus-medieval-1.6.0.mlmodel`; no changelog |

- **Languages:** Latin, Old/Middle French, Spanish/Iberian, Italian (plus Dutch etc. in the data). License CC-BY-4.0.
- **Out-of-domain CER reported:**
  - 18.9–19.5% on papal registers (arXiv 2610.35085, plus a snippet).
  - 47% on English legal cursiva anglicana scored against an *expanded* reference, which penalises a graphemic model unfairly (arXiv 2605.00977).
- **No "CATMuS v2" model was found.**
- **ICDAR 2026 CMMHWR26 competition:** built on CATMuS (test set at Zenodo 19884972). No results were found.

**CATMuS/medieval dataset** (https://huggingface.co/datasets/CATMuS/medieval, CC-BY-4.0):
- About 195k line rows: train about 153k, val 19k, test 23k, split by manuscript. The card says ">160k lines, 5M chars, 200+ manuscripts".
- 8th–16th century, about 10 languages, skewed toward 14th-c. French, Dutch and Spanish. There is a script-type field (Textualis, Semihybrida, …).
- Paper: Clérice, Pinche et al., ICDAR 2024 (HAL hal-04453952).
- Guidelines: https://catmus-guidelines.github.io. "Abbreviations MUST NOT be developed"; MUFI and Unicode are used for ꝑ ꝓ ⁊ ꝯ ꝫ, combining tilde/macron and superscript letters.

**Other Kraken medieval models** (all in the kraken repository, checked with `kraken show`):

- **TRIDIS** (Torres Aguilar), 10.5281/zenodo.10788591.
  - Documentary Latin, Old French and Spanish, 11th–16th c., 215k lines.
  - Semi-diplomatic, with abbreviations largely **expanded**. Metadata CER 7.82. MIT.
  - v2 is at 13862096. A TrOCR version is on HF: `magistermilitum/tridis_v2_HTR_historical_manuscripts`.
- **CREMMA Medieval generic 1.0.1** (7631619): 8th–16th c. Latin and French, CER 6.15. It is the predecessor of CATMuS.
- **Burchards Dekret Digital** (Schonhardt, 11th-c. Caroline Latin):
  - *expanded* model 13736584 (CER 3.58).
  - *graphematic* model 13741957.
- **Inzigkofen** Textualis / Bastarda / Cursive models (18207719 / 18207779 / 18207767). German late-medieval convent manuscripts, 2026.
- **Old Norse / Icelandic:** OICEN-HTR (23018274), AM 56 4to (20544313), AM 305 fol (20529753).
- **Segmentation:**
  - BLLA general 2026 (22879549): baseline F1 0.95, Apache-2.0.
  - **Orli** (20558179, kraken ≥7 plus the `orli` plugin, arXiv 2606.04166). Regresses baselines directly in reading order, including Hebrew and Greek, at 1920×1440 input. Not installed: it needs the plugin.
  - D-FINE region models trained on LADaS (18715364 etc.).
- **Party** (20642057, kraken ≥7 plus the `party` package):
  - A page-wise generative recognizer: Swin encoder plus a 40M byte-level Llama decoder, prompted with line positions.
  - Multilingual, covering Latin, Ancient Greek and Hebrew.
  - Not installed. Worth evaluating next as the "kraken-native VLM-ish" option.

## 2. Greek and Hebrew

**Hebrew:**
- **BiblIA_01** (Stökl Ben Ezra et al., HIP@ICDAR 2021), 10.5281/zenodo.5468286, CC-BY-SA-4.0. Metadata CER 3.00 (in-domain).
  - Ashkenazi, Italian and Sephardi bookhands. Dataset: Zenodo 5167263 (202 BnF/BAV images).
  - Script-specific variants: Ashkenazi 5468478, Italian 5468573, Sephardi 5468665.
  - Exposed as `kraken:hebrew`.
- **MiDRASH Geniza 01 v2** (Zenodo 18732245, 2026-02, CC-BY-NC-SA): Genizah Hebrew, Aramaic and Judeo-Arabic, abbreviations unresolved. The record lists only a metadata JSON, so the weights are **not** visibly downloadable (unverified).
- **Tikkoun Sofrim:** kraken plus crowdsourcing, 2.8–8.9% CER per manuscript (unverified).
- **HebVL** (Qwen3-VL-8B LoRA, `isaacmg/qwen3-vl-8b-hebrew-*`): Genizah CER about 0.20. Self-reported and unverified.

**Greek:**
- **greek_minuscule_s9-12_NFC** (von Stockhausen, BBAW, 2025-07), 10.5281/zenodo.15838142, CC-BY-SA. A "preview" model for 9th–12th c. minuscule, NFC, no CER. Exposed as `kraken:greek`.
- **Meleagre / Pal. gr. 23** (10th c.), 10.5281/zenodo.10932751. Fine-tuned from CREMMA on 70 pages, NFD, about 91% accuracy (secondary source). Exposed as `kraken:greek-meleagre`.
- **CLLG Polytonic Greek** (23999544, 2026-11, CER 3.93): for *printed critical editions*, not manuscripts. Exposed as `kraken:greek-print` for completeness.
- **LT4HALA 2026, "From Manuscript to Model: HTR for Mediaeval Greek"** (14th-c. Vat. gr. 2228): fine-tuning a medieval Greek base model reached about 6% CER with gold lines and 12% with automatic lines (unverified snippet).
- **Datasets:** EPARCHOS (Zenodo 4095301); HPGTR.
- **CHURRO** (3B VLM, EMNLP 2025, arXiv 2509.19768) covers Greek and Hebrew among 46 language clusters. It reports +6.5 pts normalised Levenshtein similarity over Gemini 2.5 Pro on handwriting.

## 3. Other engines

- **PyLaia:**
  - `Teklia/pylaia-home-alcar`: Latin cartularies, CER 8.35%, 7.85% with an n-gram LM. HOME-Alcar transcriptions are expanded (unverified).
  - `Teklia/pylaia-himanis`.
  - `johnlockejrr/pylaia_catmus_medieval`: full CATMuS, no CER.
- **TrOCR** (`medieval-data/trocr-medieval-*`, W. Mattingly): base, textualis, print, humanistica and latin-caroline fine-tunes on CATMuS, with val CER about 3.5% (self-reported, "not formally tested").
  - `dh-unibe/trocr-medieval-escriptmask`: 3.3%.
  - An independent study (arXiv 2607.03836) finds TrOCR-Medieval at 14.6% CER on CATMuS Latin, still beating >3B general VLMs.
  - TrOCR needs a separate line segmenter; BLLA could serve as one.

## 4. VLMs

**Fine-tunes for medieval material:**
- **MEDUSA 0.2:** `ENC-PSL/Medusa0.2Line-4B` / `-9B`.
  - Trained on 640k real plus 500k synthetic lines, ending with a "platinum" stage of about 222k lines in CATMuS conventions.
  - Covers Romance and Germanic languages (Middle English, MHG, Old Norse), Welsh, Old Irish, Old Czech and Old Polish.
  - Line-level with a fixed prompt. Loads with `transformers` `AutoModelForImageTextToText`.
  - CER is not on the card. The ICDAR-2026 system report, hal-05600991, could not be fetched.
  - **The strongest candidate for a VLM experiment:** feed it BLLA line crops from this service.
- `wjbmattingly/LightOnOCR-2-1B-catmus-textualis`: base 105% CER, fine-tuned 5.37% on 50 lines, with the LM frozen.
- `medieval-data/qwen2-vl-2b-catmus*`: empty cards.

**General models:**
- **Published evals:** arXiv 2605.00977 (legal Latin cursiva, 4k lines).
  - Fine-tuned CNN+LSTM+KenLM: 6.0% CER.
  - TrOCR fine-tune: 6.9%.
  - Zero-shot frontier VLMs: refused, hallucinated or inconsistent.
- **METATR** (Teklia, arXiv 2605.26712, 29 languages): "proprietary models most consistent". It is unclear whether it includes medieval sets.
- **Chandra OCR 2, Qwen3.5, GLM-OCR, PaddleOCR-VL:** no medieval numbers were found. Expect expanded or normalised output, if any, and hallucinated "plausible Latin". They cannot be trusted for graphemic fidelity without fine-tuning.

## 5. Abbreviations: graphemic vs expanded

- **Graphemic, unexpanded:** CATMuS (data and model), MEDUSA, MiDRASH, BiblIA (which uses its own editorial markup). Output like `dn̄e`, `ꝑ`, `⁊`, `qm̄`, `aīam`.
- **Expanded / semi-diplomatic:** TRIDIS, HOME-Alcar, Burchard "expanded", the Honorius Conformer (arXiv 2610.35085: 4.7% CER, trained on edition text with forced alignment).
- **Mixed:** the PP-OCRv6 base models and zero-shot VLMs.
- **Pipeline recommendation:** run a graphemic HTR (CATMuS), then a separate expansion step. Options for that step:
  - **PEN** (Pre-Editorial Normalization, arXiv 2602.13905): ByT5, Old French and Latin, 6.7% CER. Release of the weights is unconfirmed.
  - `mschonhardt/abbreviationes-v2`: ByT5 Latin expander (unverified).
  - A small LLM prompted to expand, which risks "plausible" rewrites.
- **Effect on our eval:** our GT has both variants. CATMuS output should be scored against `*.diplomatic.md`, and an expanded model (`kraken:tridis`) against `*.md`.

## 6. Measured on the eval pages

These are BLLA-general + recognizer runs on the 5 `evals/images/med_*.jpg` pages, CPU, M1 Ultra.
- **CER** = Levenshtein / len(GT), NFC, whitespace-normalised.
- **"Loose"** additionally folds case, u/v, i/j, ſ, punctuation, & vs ⁊, and tilde/overline vs macron.
- Script: `eval_cer.py`. Raw rows: `results_*.jsonl`.

CER is shown as strict / loose. Each cell is scored against the diplomatic GT (`*.diplomatic.md`, unexpanded) and the expanded GT (`*.md`). Seconds are for CPU, 8 threads, measured when the server had no other requests queued.

| page (script) | model | vs diplomatic | vs expanded | s/page |
|---|---|---|---|---|
| latin_90d (Caroline/Romanesque, 12th c.) | **catmus-medieval 1.6.2** | **9.2 / 6.7** | 15.5 / 14.0 | 12 |
| | catmus-medieval 1.5.0 | 9.3 / 6.7 | 15.5 / 13.8 | 12 |
| | catmus 1.6.2 + bundled 7.1.1 BLLA | 8.8 / 6.6 | 15.0 / 13.6 | 12 |
| | ppocrv6-medium (kraken 7.1 base) | 8.7 / 5.8 | 14.2 / 12.4 | ~100 |
| | tridis (expanding) | 16.6 / 11.5 | **10.1 / 4.8** | ~37 |
| | latin-expanded (Burchard) | 33.8 / 33.8 | 29.4 / 28.9 | 12 |
| latin_8c5 (Gothic textualis psalter, 13th c.) | **catmus-medieval 1.6.2** | **14.1 / 10.0** | 20.3 / 19.3 | 14 |
| | catmus-medieval 1.5.0 | 15.1 / 11.2 | 21.4 / 20.4 | 14 |
| | catmus 1.6.2 + bundled BLLA | 15.8 / 11.9 | 22.2 / 21.3 | 13 |
| | ppocrv6-medium | 13.5 / 8.7 | 20.3 / 19.2 | ~100 |
| | tridis | 21.8 / 18.1 | **15.4 / 11.8** | ~40 |
| | latin-expanded | 60.3 / 60.3 | 57.7 / 57.5 | 14 |
| enm (Middle English, Anglicana, c. 1400) | **catmus-medieval 1.6.2** | **17.0 / 15.4** | 18.3 / 17.4 | 16 |
| | catmus-medieval 1.5.0 | 17.4 / 16.0 | 18.9 / 18.1 | 15 |
| | ppocrv6-medium | 15.9 / 14.7 | 17.6 / 17.2 | ~100 |
| | tridis | 38.2 / 34.2 | 36.2 / 32.3 | ~40 |
| greek (Byzantine minuscule Gospels, 11th–13th c.) | **greek (BBAW minuscule s9–12)** | **15.3 / 14.5** | 15.8 / 14.8 | 17 |
| | ppocrv6-medium | 19.7 / 19.2 | 20.1 / 19.7 | ~100+ |
| | greek-meleagre | 41.3 / 41.1 | 41.5 / 41.3 | 9 |
| | greek-print (CLLG) | 68.1 / 67.7 | 68.2 / 67.9 | slow |
| | catmus-medieval (wrong script) | 90.0 | 89.9 | 16 |
| hebrew (Italian/Ashkenazi semi-cursive, 1475–99) | **hebrew (BiblIA) + bundled BLLA** (service default) | **31.5 / 26.7** | 31.9 / 27.9 | 11 |
| | hebrew + general BLLA | 36.8 / 34.3 | 37.0 / 34.8 | 12 |
| | ppocrv6-medium + general BLLA | 28.8 / 26.7 | 29.3 / 27.5 | ~110 |

**Observations:**
- **CATMuS on Latin.** Diplomatic CER is 9–14% (7–10% loose) on the two Latin bookhands, which is about the usual out-of-domain figure for CATMuS. The remaining errors are of three kinds:
  - c/t and l/i confusions and missing word separation.
  - **Painted or decorated initials, which are almost always dropped.** The psalter has one at every verse.
  - The GT using macron where the model outputs tilde. The loose score folds this.
- **TRIDIS** is the best choice when *expanded* text is wanted: 10% and 15% strict, 4.8% loose on the Caroline page. It is about 3x slower and weak on Middle English.
- **Kraken 7.1 PP-OCRv6 medium** is about 1–2 points better than CATMuS across the board, but about 8x slower on CPU, and its abbreviation behaviour is mixed. MPS was not tested. It is a good base for fine-tuning.
- **Greek.** The BBAW minuscule preview model is usable at 15% CER. The printed-edition CLLG model is not.
- **Hebrew.** BiblIA is weak on this late semi-cursive page (about 30%). It confuses נ/פ, א/מ and ר/כ, and the general BLLA fragments marginal and small-script lines. **Fine-tuning on target hands is needed.**
- **Speed.** BLLA segmentation takes about 6–10 s per page on CPU and is the bulk of the time; CTC recognition takes about 1 s.
- **Single-page caveat.** Each script has only 1–2 pages, so these numbers are indicative only.


## 7. Fine-tuning plan

### Option A (cheapest, highest expected value): fine-tune Kraken

- **Starting point:** CATMuS 1.6.2.
- **Data:** your own pages, 10–50 corrected pages per hand or collection. Correct them in eScriptorium, or from this service's `lines` output converted to PageXML.
- **Command:**
  ```
  ketos train -f page --load catmus-medieval-1.6.2.mlmodel --resize union *.xml
  ```
  Kraken 7 uses `--load` for fine-tuning and `--resume` to continue a training run.
- **Expected gain:** literature reports 15–20% down to 6–9% CER after fine-tuning on about 10 pages (TRIDIS, Honorius registers).
- **Cost:** minutes to an hour on CPU or MPS. Do the same for Greek and Hebrew from BiblIA or greek_minuscule.
- **Alternative base:** kraken 7.1 `ppocrv6-medium`. It is stronger per its card but mixes conventions, so it needs fine-tuning before its output is consistent.

### Option B: LoRA fine-tune a small VLM on CATMuS lines

1. **Data.** Export HF `CATMuS/medieval` as line crops plus text: 153k train lines, about 5M characters, a few GB of JPEGs.
   - Optionally add TRIDIS for an "expanded" variant, using two prompts: graphemic and expanded.
   - Hold out by manuscript using the official val/test split.
   - Add our own pages' BLLA line crops for domain adaptation.
2. **Models, in order of preference.**
   - **Qwen3.5-0.8B or 2B.** Supported by Unsloth and mlx-vlm training. It is likely the MEDUSA base family, which is evidence it works.
   - **GLM-OCR 0.9B and PaddleOCR-VL 0.9B.** These are strong OCR priors. PaddleOCR-VL has an official ERNIEKit LoRA SFT recipe. Whether mlx-vlm can train either is **unverified**.
   - **LightOnOCR-2-1B.** A proven 5.4% CER result on CATMuS textualis.
3. **Apple Silicon (M1 Ultra 128 GB).**
   - Install `pip install "mlx-vlm[train]"`. The entry point is `python -m mlx_vlm.train`; there is no `mlx_vlm.lora` in the current tree.
   - Flags: `--train-type lora`, `--quantization-bits 4` (optional), `--train-vision` (optional), `--train-on-completions`, `--batch-size`, `--gradient-accumulation-steps`, `--iters`, `--adapter-file`.
   - Data is JSONL with `messages` plus `images`.
   - Line images are small (about 100×1500 px, so a few hundred visual tokens). Expect roughly 2–5 lines/s for a 0.8–2B model, which is about 10–20 h per epoch over 153k lines. This is my estimate, not measured. Start with a 20–30k-line stratified subset for 1 epoch (2–4 h) and evaluate.
4. **Cloud.**
   - Hardware: one H100 or A100 80 GB, with Unsloth or ms-swift/LLaMA-Factory for Qwen3.5.
   - Settings: LoRA r=16–64 on the LLM, plus a vision tower LoRA or unfrozen merger. Batch 32–64 lines, LR 1e-4 to 2e-4, 1–2 epochs over 153k lines.
   - Time: about 2–6 GPU-hours (my estimate), roughly $5–20 at current spot prices.
5. **Expected result.**
   - Zero-shot small VLMs score above 50–100% CER on medieval lines (LightOnOCR base: 105%).
   - CATMuS fine-tunes reach about 4–6% in-domain (self-reported).
   - Out-of-domain hands will be worse. Combine with Option A-style per-collection data.
   - The VLM's advantage over Kraken is mostly language-model smoothing and robustness on difficult or damaged lines. Its risk is plausible hallucination. Keep the Kraken output as a cross-check, for example by flagging lines where the two disagree.
6. **Serving.** Keep this service's BLLA segmentation and send line crops to the fine-tuned VLM (an mlx-vlm server or vllm). A `vlm:` model id could be added to `app.py` later.
