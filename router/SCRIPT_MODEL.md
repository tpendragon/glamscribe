# Crop-level script and orientation model

`model/script_crops.onnx` (5.0 MB, fp16 weights, MobileNetV4-small, 2.5M params) reads
224 px windows of a page and says which script each shows (or none) and how the
window is rotated. A page vote turns that into the page's scripts and rotation.
It replaces the page classifier's (`router.onnx`) script and orientation heads,
which see only a 512 px thumbnail: too small to tell Hebrew from Latin or Greek
from Cyrillic. The page classifier still supplies material, layout and has_text.

## Results (eval pages are the test set; nothing was tuned on them)

Script, page level (`router_scripts` vs `data/eval_key.json`; 7 Chinese table pages
added with key `han`):

| | 40-page key | + 7 Chinese tables | size | per page |
|---|---|---|---|---|
| page classifier (`router.onnx`) | 29/40 | 29/47 | 10 MB | 24 ms |
| OCRia-nano-1 (line router + OCR) | 34/40 | 38/47 | 48 MB | 0.5 s |
| qwen3.5:4b as the classifier | 39/40 | – | 4 GB | 1.6 s |
| **script_crops.onnx v2** | **38/40** | **45/47** | **5 MB** | 56 ms CPU (ORT), 260 ms browser WASM |

Remaining misses: a Spanish poster (cyrillic + latin) and a Spanish table read as han.

Routing with no catalogue hint (`PageRouter.decide/3`): the pipeline matches the
one the page gets with its right scripts on **46/47** eval pages with the script
model, 34/47 with the page classifier alone (fixed: Hebrew print, medieval Hebrew,
Japanese woodblock, all 8 Chinese tables, both Chinese TOCs; broken: the Spanish
table, sent to Ovis).

Orientation, every eval page rotated 0/90/180/270: **205/216** (page classifier
179/216). Hebrew upright and upside down: 12/12 (page classifier 6/12). Pages
are rotated only when ≥ 80% of text windows (text-weighted) vote for the
orientation: the summed probability saturates at 1.0 even when wrong. On the
407 held-out validation pages: 389/390 upright pages left upright, 286/391
upside-down copies corrected, 2 wrong rotations. So unlike the page classifier's,
this model's rotation is trusted on Hebrew (`rotate_source: "script_model"`).

The vote runs only in Elixir (`GlamScribe.ScriptModel.aggregate/3`); browsers
(`browser_worker/script.js`) and the command-line worker send the per-window
outputs raw (`GlamScribe.RawClassification`). Against the Python reference
(`script_reference.py`): Elixir's own model run gives the same decisions on
57/57 eval pages; a browser's raw outputs, voted in Elixir, on 56/57 (a near-tie
flipped by canvas vs PIL resizing; window probabilities differ by 0.004 on average).

## How a page is read (`script_infer.py`, `model/script_labels.json`)

1. Resize the page so its long side is 1600 px and, separately, 800 px (big type).
2. Tile each into 224 px windows (stride 224, last window flush with the edge;
   offsets `floor(i*(n-224)/(k-1) + 0.5)`): ~52 windows for a book page.
3. Run them as one batch (uint8 NHWC; normalisation is in the graph).
4. A window is text when 1 - p(none) ≥ 0.7; fewer than 4 text windows → no text.
5. Script share = text-weighted mean of the window distributions (none removed);
   report every script with share ≥ 0.35 (else the top one). Class `kana` means
   Japanese text and is reported as han + kana.
6. Orientation = argmax of the text-weighted summed log-probs; rotate when ≥ 0.8
   of the text weight votes for it.

The vote thresholds were chosen on held-out validation pages (`script_tune.py`).
Validation pages are single-script, which favours a high share threshold: a
secondary script needs ≥ 35% of the text to be reported.

## Data

All pages come from Princeton Digital Collections and Figgy's public catalogue,
excluding eval items; train/val split by item hash (10% val).

- `script_sample.py`: items whose catalogue languages all map to one script
  class; interior pages only (covers and target cards are mostly Latin); images
  at `!1600,1600`. Figgy supplies the CJK items (Digital Collections lists 9
  Chinese and no Korean items), Greek papyri and manuscripts, Hebrew manuscripts,
  Coptic and more. 4,768 pages.
- `script_prep.py teacher`: qwen3.5:2b (39/40 on script, like the 4b) checks
  every page; a page is kept only when it agrees with the catalogue script.
  Checked-by-eye exceptions: the 2B adds Devanagari to Nastaliq/Naskh pages and
  Cyrillic to Greek capitals (accepted as arabic / greek); it can't read Greek
  papyrus cursive (catalogue "Greek, Ancient" pages with text are kept as greek);
  Korean hanja pages become han; Punjabi pages read as Arabic are Shahmukhi.
  Japanese pages split between "han" and "kana" by teacher noise are dropped
  rather than risk teaching han ↔ kana.
- `script_prep.py layout`: PP-DocLayoutV3 regions. Training windows come from
  text regions; "none" windows from outside all regions, image regions and
  pages without text.

Kept: 3,767 pages (train 3,360 / val 407): greek 572, hebrew 506, arabic 416,
latin 413, han 350, cyrillic 308, none 239, bengali 220, devanagari 220,
kana 202, other 142, ethiopic 138, hangul 38, gurmukhi 3 (Princeton's Punjabi
items are almost all Shahmukhi ephemera; the router has no Gurmukhi route).

## Training (`script_train.py`)

Random windows of 180–480 px (at 1600 px page scale) resized to 224, class-balanced,
15% none, random 90° rotations (orientation head; ignored for none), grey/blur/
brightness jitter. ImageNet-pretrained MobileNetV4-small, AdamW 1e-3 one-cycle,
12 epochs × 24k windows (~18 min on an M-series GPU). The checkpoint is chosen on
held-out-item crop accuracy (0.903 script, 0.917 orientation).

```
python3 -I script_sample.py
../model_server/.venv/bin/python script_prep.py layout
.venv/bin/python script_prep.py teacher --model qwen3.5:2b --workers 2
.venv/bin/python script_train.py --epochs 12 --name scr_mnv4s_v2
.venv/bin/python script_tune.py weights/scr_mnv4s_v2.pt
.venv/bin/python script_export.py weights/scr_mnv4s_v2.pt --fp16
.venv/bin/python script_reference.py      # reference for the Elixir/browser parity checks
```

## Where it runs

- Command-line worker: `PageRouter.raw_page/1` runs it on the
  1600 px image when `router/model/script_crops.onnx` exists.
- Browsers: the route task loads `script.js` lazily (the model from Hugging Face,
  worker.js `PAGE_MODELS`)
  and fetches the 1600 px image; without it, the page classifier's outputs are
  sent alone. Bench: `node browser_worker/bench/bench_script.mjs <port>` compares the raw window
  outputs with `results/script_python.json`.
- Either way the raw outputs go to `GlamScribe.RawClassification.classify/1`,
  which votes, merges with the page classifier (`PageRouter.merge_script/2`) and
  hands the result to `PageRouter.decide/4`.

## Known weak spots

- han vs kana: Chinese handwriting and kanji-only Japanese crops look alike;
  the catalogue language usually settles it before the classifier is asked.
- Gurmukhi and Hangul have little or no data.
- Secondary scripts below 35% of the text (a Latin caption on a Hebrew page)
  aren't reported.
