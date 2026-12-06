# Page-type router

A tiny image classifier that picks an OCR pipeline from a page image. It is distilled from a local VLM teacher (Ollama `qwen3.5:9b`) trained on 1,825 sampled Princeton Digital Collections pages.

Its script and orientation heads are superseded by the crop-level script model (`model/script_crops.onnx`, see [SCRIPT_MODEL.md](SCRIPT_MODEL.md)), which reads the page at 1600 px; this classifier still supplies material, layout and has_text.

Heads (outputs of `model/router.onnx`, all probabilities):

| output | type | classes |
|---|---|---|
| `scripts` | multi-label (sigmoid, thr 0.5) | latin, cyrillic, arabic, han, kana, hangul, greek, hebrew, devanagari, bengali, gurmukhi, ethiopic, other, none |
| `material` | softmax | printed, typewritten, handwritten_modern, manuscript_premodern, woodblock, mixed_form, none |
| `layout` | softmax | simple, multi_column, complex, table_or_toc, image_only |
| `has_text` | sigmoid [N,1] | |
| `rotated_text` | sigmoid [N,1] | |
| `orientation` | softmax | 0, 90, 180, 270 (degrees the image is rotated clockwise from upright) |

`model/labels.json` is the contract for Elixir. It gives the class lists, thresholds, decoding rules, and exact preprocessing:
1. Convert to RGB.
2. If the image is larger than 512 px, downscale to max 512 px (training images are IIIF `!512,512` thumbnails).
3. Letterbox to 512×512: scale the long side to 512 with bilinear resampling, then paste centred on white (255,255,255) at offset `floor((512-nw)/2)`, `floor((512-nh)/2)`.
4. Divide by 255, then normalise with ImageNet mean/std.
5. Lay out as NCHW float32, input name `image`, dynamic batch.

## Files
- `sample.py`: builds `data/pages.jsonl` and `data/images/` (stratified sample, done earlier).
- `label.py`: teacher labelling via Ollama `/api/chat` (JSON-schema `format`, temperature 0, `think:false`). Images are sent at 512 px.
- `data/eval_key.json`: answer key for the 40 original eval pages (`evals/pages*.json`). Built from the page category, the ground-truth notes and a visual check. Ambiguous cases list several acceptable answers.
- `data/labels.jsonl`: teacher labels for all 1,825 pages. Each record also has `prior_scripts` (from the catalogue language) and `prior_disagree`.
- `data/teacher_eval/`: per-teacher/prompt eval runs and the probe set.
- `train.py`: trains the classifier and the logistic-regression baseline. Output goes to `weights/` (gitignored).
- `export.py`: exports to ONNX (opset 17, outputs already sigmoid/softmax), writes `labels.json`, checks parity with onnxruntime and measures CPU latency.

## Relabel / retrain
Run all commands from `router/`. The environment is `UV_PROJECT_ENVIRONMENT=$PWD/.venv uv sync --managed-python --python 3.12`.
```
.venv/bin/python label.py eval  --model qwen3.5:9b --prompt v5      # score a teacher on the 40 eval pages
.venv/bin/python label.py probe data/teacher_eval/probe_ids.txt     # spot-check specific pages vs catalogue language
.venv/bin/python label.py label --model qwen3.5:9b --prompt v5 --workers 2   # resumable; appends to data/labels.jsonl
.venv/bin/python train.py --arch mobilenetv4_conv_small --size 512 --epochs 60 --name mnv4_512_bal
.venv/bin/python export.py weights/mnv4_512_bal.pt
```
To relabel from scratch, move `data/labels.jsonl` away first. Keep `--workers` at 1–2, because the GPU is shared with the OCR eval queue. Labelling took about 2.5 h at 3–5 s/page.

## Teacher selection (40 eval pages, 512 px input)

| teacher / prompt | script | material | layout | s/page |
|---|---|---|---|---|
| gemma4:e4b v1 | 0.95 | 0.875 | 1.00 | 1.1 |
| qwen3.5:4b v3 | 0.975 | 0.875 | 0.95 | 1.4 |
| qwen3.5:9b v1 | 1.00 | 0.875 | 0.95 | 3.2 |
| qwen3.5:9b v3 @1024 px | 1.00 | 0.875 | 1.00 | 4.5 |
| **qwen3.5:9b v5 (used)** | **1.00** | **0.95** | **0.95** | 3.0 |

has_text and rotated_text were 100% for every teacher. The main fix in v4/v5 was for typewritten pages: every model called typescript "printed" until I added an auxiliary `monospaced_typewriter` boolean, decoded before `material`, plus a rule that maps printed or handwritten_modern to typewritten when it is set. Higher resolution did not help. v5 also adds an Ethiopic description (v4 called Ge'ez "other", "hebrew" or "greek") and a rule that covers and shelf-mark-only pages are `has_text=false`. Remaining teacher misses are the Hebrew and Urdu typescripts (labelled printed or handwritten) and one table labelled complex.

Label distribution (1,825 pages):
- scripts: latin 1045, arabic 287, cyrillic 245, none 142, devanagari 71, bengali 31, other 25, ethiopic 23, han 18, hebrew 14, greek 13, kana 12, gurmukhi 3, hangul 0
- material: printed 1208, manuscript_premodern 217, none 142, handwritten_modern 117, typewritten 106, mixed_form 25, woodblock 10
- layout: simple 706, complex 642, multi_column 277, image_only 164, table_or_toc 36
- rotated_text: 21 true

56 pages disagree with the catalogue-language prior. Most of these are cases where the teacher is right: "MICROFILMED AT PRINCETON" target cards and covers with Latin labels inside Arabic or Cyrillic items. A few Ethiopic pages are still called other/latin.

## Classifier results
The split is by item (hash of item_id): 1,568 train / 257 held-out pages (196 items). Held-out metrics are measured against teacher labels. Eval-page metrics are against `data/eval_key.json`.

| model | params | scripts exact / macro-F1 | material acc / mF1 | layout acc / mF1 | has_text | orientation (synthetic) | eval: script / material / layout |
|---|---|---|---|---|---|---|---|
| baseline: frozen mnv4-small @512 + logreg | 2.5M | 0.739 / 0.386 | 0.856 / 0.615 | 0.782 / 0.669 | 0.969 | – | 0.70 / 0.775 / 0.90 |
| mnv4-small @384, 25 ep | 2.5M | 0.712 / 0.330 | 0.856 / 0.558 | 0.817 / 0.755 | 0.965 | 0.831 | 0.65 / 0.85 / 0.925 |
| mnv4-small @512, 25 ep | 2.5M | 0.720 / 0.341 | 0.852 / 0.563 | 0.825 / 0.748 | 0.969 | 0.844 | 0.625 / 0.925 / 0.95 |
| mnv4-small @512, balanced, 60 ep (shipped until 2026-12-03) | **2.5M** | **0.685 / 0.429** | **0.860 / 0.572** | **0.844 / 0.769** | **0.981** | **0.842** | **0.725 / 0.90 / 0.90** |
| efficientnet_b0 @512, balanced, 60 ep | 4.0M | 0.697 / 0.398 | 0.864 / 0.637 | 0.821 / 0.737 | 0.953 | 0.858 | 0.725 / 0.90 / 0.95 |
| mnv4-small @512, + photographed books, edges aug, cw^0.25 (v2, 2026-12-03) | 2.5M | 0.795 / 0.488 | 0.901 / 0.612 | 0.870 / 0.824 | 0.978 | 0.915 | 0.65 / 0.85 / 0.975 |
| v3: + modern Arabic-script print (shipped 2026-12-03) | 2.5M | 0.780 / 0.392 | 0.887 / 0.589 | 0.873 / 0.807 | 0.977 | 0.884 | 0.625 / 0.85 / 0.925 |
| **v4: + modern handwriting (2026-12-06; held-out split now 637 pages, v3 scores 0.757 / – , 0.810 / 0.590, 0.851 on it)** | **2.5M** | **0.848 / 0.371** | **0.874 / 0.689** | **0.873 / 0.846** | **0.970** | **0.910** | **0.60 / 0.875 / 0.925** |

"Balanced" means rare-script and rare-material oversampling plus a `pos_weight` on the scripts BCE. This trades a little Latin-dominated exact-match accuracy for better rare-script recall. rotated_text has only 6 held-out positives, and the model essentially never fires it (F1 0–0.29), so treat it as unusable for now.

Shipped model: `model/router.onnx`, 10.1 MB fp32, 2.53M params.
- CPU (onnxruntime, batch 1): 35 ms/image on 1 thread, 12 ms on 4 threads. A 384 px input would be about 21/7 ms.
- PyTorch vs ONNX: max abs diff 1.3e-6 over 10 images, with identical argmaxes.

Per-class held-out script F1 (shipped model): latin 0.82, arabic 0.82, cyrillic 0.56, devanagari 0.44, none 0.87, other 0.44, bengali 0.40, han 0.29, kana 0.50, greek/ethiopic/gurmukhi 0.00. The rare scripts have only 1–9 held-out pages, so these numbers are noisy.

Orientation (self-supervised: each training thumbnail is rotated cw by k·90° with P(k=0)=0.4, the other heads keep their labels):
- Held-out accuracy over all 4 synthetic rotations is 0.84. The main confusions are 90↔270 and 0↔180.
- On the 50 real eval pages (all upright except `geniza__99b5065d_001`), accuracy is 0.86, and `geniza__99b5065d_001` is predicted 180 (p=0.99).
- However, **upright Hebrew pages are also predicted 180 with high confidence**: `geniza__99b5065d_000`, both `he_print` pages and `geniza__b72e881c_002`. The geniza "pass" is therefore partly a Hebrew bias, since there are only 14 Hebrew training pages. 4-rotation test-time averaging does not fix this. Don't auto-rotate when `hebrew` is predicted.


### 2026-12-03: photographed printed books
The material head called left-hand pages of printed books photographed open `manuscript_premodern` (0.66-0.81). In the first sample, Princeton's manuscripts are photographed as bound codices and its printed books are mostly flat scans, so it learned page edges and bindings as "manuscript".
- **More data:** `sample_extra.py` added 1,022 teacher-labelled pages: 452 Ivy+ printed books photographed open, 346 Internet Archive library scans and 224 more Princeton manuscripts. Three Columbia placeholder images ("unavailable") were dropped.
- **Edge augmentation:** `train.py --p-edges 0.25` (`book_edges`) draws a page stack, gutter shadow and dark backdrop on a quarter of training images, whatever their material.
- **Softer class weights:** `--cw-power 0.25` gives material/layout class weights of 1/count^0.25. The inverse square root pushed printed toward typewritten once printed was ~2,000 pages.

The held-out split now has 453 pages, and the old model scores 0.863 material accuracy on it. Pages called manuscript in the misrouted book (pp. 330-352): 10/23 with the old model, 0/23 with the new one. Ivy+ printed pages called manuscript: 10/88, now 1/88.

Run: `train.py --arch mobilenetv4_conv_small --size 512 --epochs 60 --cw-power 0.25 --name mnv4_512_edges_cw25_v2`. Hub commit `2241e91c`.

**v3 (same day).** v2 called a typeset 2014 Urdu booklet page `manuscript_premodern` (0.48 vs 0.43 printed). The added Princeton manuscripts are mostly Arabic-script, so Arabic-script pages were 252 manuscript to 145 printed. `sample_extra.py princeton` added 274 modern Urdu, Persian, Arabic and Sindhi pages (pamphlets, booklets, reports, books).
- Arabic-script print eval pages called printed: old 6/15, v2 5/15, v3 15/15.
- Held-out material accuracy (now 487 pages): 0.887 (v2 0.885).
- Trade-offs: 3/43 Princeton manuscript pages called printed, and two Japanese woodblock eval pages missed. Neither costs reading quality: browser-chandra2 reads those woodblock pages at least as well as lighton4b, and Arabic manuscripts on the print route go to browsers (19.5% vs 17.5% CER).

Run name `mnv4_512_v3`; Hub commit `de80f376`.

### 2026-12-06: modern handwriting
v3 called handwritten library cards on squared paper `printed` at low confidence (Jolas card: printed 0.40, typewritten 0.20, handwritten_modern 0.18). The material head takes its top class with no threshold. A threshold flipped more truly printed pages than handwritten ones, so the fix is data: the labels had 148 handwritten_modern and 44 mixed_form pages against 2,074 printed, and no squared-paper cards.
- **More data:** 1,014 teacher-labelled pages (408 items) from `sample_extra.py wellcome` (623: letters, diaries, case books, ledgers, recipe books, card indexes, graph paper), `europeana` (Europeana 1914-1918 family letters, diaries, postcards and pay books, 145; Austrian National Library 27, Czech National Library 13, Dublin City Library and Archive 9, Heidelberg 7, YIVO 5) and `archive --query collection:sifieldbooks` (Smithsonian field books, 185). The teacher called 523 of them handwritten_modern, 207 mixed_form, 91 printed, 77 none, 61 manuscript_premodern and 55 typewritten. Totals are now handwritten_modern 671, mixed_form 251, printed 2,165.
- **Held out of training:** the Sylvia Beach Papers lending-library cards (`data/holdout_beach/`, 78 pages, material checked by eye: 51 handwritten cards, 15 blank card backs, 11 photographs, 1 typed letter), and one whole institution, the University of Graz letters from Europeana (`data/holdout_graz/`, 42 pages: 22 handwritten and 16 typed letters, teacher labels checked by eye).
- Same recipe as v3: `train.py --arch mobilenetv4_conv_small --size 512 --epochs 60 --cw-power 0.25 --no-baseline --name mnv4_512_v4_hw` (best epoch 56), `export.py`, `export_uint8.py`. Same graph and size.

| set | v3 | v4 |
|---|---|---|
| held-out split, material (637 pages) | 0.810 | 0.874 |
| held-out, handwritten_modern recall (100) | 0.67 | 0.78 |
| held-out, mixed_form recall (50) | 0.26 | 0.80 |
| held-out, printed recall (329) | 0.951 | 0.948 |
| held-out, printed pages called handwritten_modern or mixed_form (routed as handwriting) | 9 | 3 |
| held-out, printed pages called typewritten | 2 | 8 |
| original 487 held-out pages, material | 0.887 | 0.887 |
| Beach hold-out, material (78) | 0.654 | 0.885 |
| Beach handwritten cards called printed (51) | 9 | 1 |
| Beach handwritten cards on the handwriting route (handwritten_modern or mixed_form) | 39 | 50 |
| Beach blank card backs called none (15) | 4 | 14 |
| Graz handwritten letters, handwritten_modern (22) | 13 | 17 |
| Graz typed letters, typewritten (16) | 6 | 6 |
| eval pages, material (40) | 0.85 | 0.875 |
| photographed printed book pp. 330-352 called printed (20 text pages, 3 blank) | 20 | 20 |

On the original held-out pages, handwritten_modern recall falls from 16/22 to 10/22. Most of those flips are teacher-label noise, and the new call is the better one: blank versos and mounts now come out none, and a cartoon, a landscape print and typeset Urdu booklets come out printed. The real regression is printed → typewritten (2 → 8 held-out pages, and one English print eval page, `en_print__df64d289_008`). Some of those pages are typed captions or typewriter-like newsletters. Typed letters from Graz are still called printed by both models (10/16).

Run name `mnv4_512_v4_hw`; Hub commit `55d61e5e`.

## Known confusions
- **Scripts:** small or rare scripts collapse to `latin`. On the eval pages, the shipped model predicts medieval Greek, both Hebrew prints, medieval Hebrew and the Chinese TOCs as latin, the Greek poster as cyrillic, the Chinese table as arabic, and the woodblock kanji as kana or other. The Russian magazine pages are correct. Cyrillic vs Latin is the weakest common pair (F1 0.56). The teacher reads these correctly at 512 px, so the student is short of data, not resolution.
- **Material:** typewritten→printed or handwritten, mixed_form→printed or handwritten, manuscript_premodern↔handwritten_modern. Paintings or engravings with no text tend to come out as handwritten_modern (visual__* eval pages).
- **Layout:** simple↔complex/multi_column (inherently fuzzy), simple→image_only on sparse pages.

## Recommendations
1. Use the router for material, layout, has_text and orientation (with the Hebrew caveat). For scripts, use it only as a prior: trust `arabic`, `latin` and `none`, and fall back to catalogue language metadata (or a cheap VLM call) when they disagree or when the max script probability is below about 0.7.
2. The biggest lever for scripts is more pages with rare scripts. Either label 3–5k more sampled pages (about 4 h of teacher time), or add synthetic rendered-text pages; macOS ships fonts for every script class here (Kefa for Ethiopic, Gurmukhi MN, Bangla MN, SF Hebrew, Geeza Pro, Hiragino, and so on). A script-only loss on synthetic data would also fix the Hebrew/orientation bias.
3. rotated_text needs more positives (21 total) before it is usable.
