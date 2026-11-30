---
license: apache-2.0
library_name: onnx
pipeline_tag: image-classification
tags:
  - onnx
  - ocr
  - document-layout
  - script-identification
  - orientation-detection
---

# OCR runner page models

These are the three small models an OCR runner coordinator sends to its
volunteers (browsers and the command-line worker). They run before any text
is read, to work out what a page is and which OCR model should read it.

| File | Size | What it does |
|---|---|---|
| `router_uint8.onnx` + `labels.json` | 10 MB | **Page classifier.** Reads a 512 px thumbnail and gives the material (print, typescript, handwriting, …), the layout, and whether the page has text. |
| `script_crops.onnx` + `script_labels.json` | 5 MB | **Script and orientation.** Reads 224 px windows of the page and gives each window's script (14 classes) and rotation (0/90/180/270°). A vote turns these into the page's scripts and the rotation needed to set it upright. |
| `pp_doclayout_v3_fp16.onnx` | 68 MB | **Layout.** Finds regions (text, title, table, picture, …) and their reading order. Browsers run this version. |
| `pp_doclayout_v3.onnx` | 134 MB | The same layout model in fp32, used by the command-line worker and the coordinator. |
| `example.py` | | Runs the page classifier and the script model on page images. |

Each label file describes its model's inputs, preprocessing, outputs and
(for the script model) the vote.

## Usage

`example.py` needs only `onnxruntime`, `numpy` and `Pillow`:

```bash
pip install onnxruntime numpy pillow huggingface_hub
hf download tpendragon/ocr-runner-page-models --local-dir page-models
python page-models/example.py page-models page.jpg
```

Both models take uint8 RGB pixels in NHWC order and normalise inside the
graph, so the only preprocessing is resizing.

**Page classifier.** Letterbox the page onto a white 512×512 canvas and run it
once. The `scripts` output is multi-label (threshold 0.5). `material` and
`layout` are softmax outputs; take the argmax.

```python
s = 512 / max(img.size)
nw, nh = max(1, round(img.width * s)), max(1, round(img.height * s))
canvas = Image.new("RGB", (512, 512), (255, 255, 255))
canvas.paste(img.resize((nw, nh), Image.BILINEAR), ((512 - nw) // 2, (512 - nh) // 2))
scripts, material, layout, has_text, rotated_text, orientation = router.run(
    None, {"image_u8": np.asarray(canvas)[None]})
```

**Script and orientation.** Resize the page so its long side is 1600 px, and
again to 800 px (for large display type). Cut each into overlapping 224 px
windows and run them all as one batch. Then vote:

1. A window counts as text when 1 − p(none) ≥ 0.7. With fewer than 4 text windows, the page has no text.
2. A script's share is the text-weighted mean of the windows' script probabilities. Every script with a share of at least 0.35 is reported.
3. The page orientation is the argmax of the text-weighted summed log-probabilities. The page is rotated only when at least 80% of the text weight votes for that orientation.

`example.py` has the window offsets and the vote in full, about 40 lines.

## Example outputs

Output of `example.py` on pages from the project's eval set. Two pages were
rotated by hand to show orientation. Script shares list the top three.

| Page | Page classifier | Script model |
|---|---|---|
| English typescript | scripts `latin`, material `typewritten`, layout `simple` | `latin` (latin 0.74, other 0.06, hebrew 0.06); upright, no rotation |
| Modern Greek poster (red sans) | scripts `latin` + `devanagari` ✗, material `printed`, layout `complex` | `greek` (greek 0.44, cyrillic 0.27, latin 0.26); upright |
| Hebrew typescript | scripts `latin` + `hebrew`, material `typewritten` | `hebrew` (0.97); upright, 100% of votes |
| Same Hebrew page, upside down | scripts `latin` ✗ | `hebrew` (0.96); orientation 180°, 100% of votes → **rotate 180** |
| Russian magazine page | scripts `cyrillic`, material `printed`, layout `complex` | `cyrillic` (0.75); upright, 97% of votes |
| Same page, turned 90° | scripts `cyrillic` | `cyrillic` (0.74); orientation 270°, 81% of votes → **rotate 270** |

A single line of output looks like this:

```json
{"scripts": ["latin", "devanagari"], "material": "printed", "layout": "complex", "has_text": true}
{"has_text": true, "scripts": ["greek"], "shares": {"greek": 0.44, "cyrillic": 0.27, "latin": 0.26},
 "orientation": 0, "orientation_votes": 0.74, "rotate": 0}
```

The examples show why there are two classifiers. The page classifier sees only
a 512 px thumbnail. It is good at material and layout, but it confuses
small-type scripts and doesn't notice upside-down Hebrew. The script model
reads text-sized windows. So the coordinator takes the scripts and rotation
from the script model, and material, layout and has-text from the page
classifier.

## Where they come from

- **Page classifier and script model.** Trained by the OCR runner project:
  MobileNetV4-small (timm, ImageNet-pretrained) fine-tuned on pages from
  Princeton University Library's public digital collections. A Qwen 3.5
  teacher model labelled the pages, with exceptions checked by eye.
  - The page classifier (2.5M params, uint8) was trained on 1,825 pages.
  - The script model (2.5M params, fp16 weights) was trained on 3,767 pages in 14 scripts.
  - On the project's hand-transcribed eval pages, which were kept out of
    training, the script model gets the page's script right on 45 of 47 pages
    and the orientation right on 205 of 216 rotated copies. The page
    classifier scores 29 of 47 and 179 of 216.
  - On 390 held-out upright pages, the script model left 389 upright.
- **Layout model.**
  [PaddlePaddle/PP-DocLayoutV3](https://huggingface.co/PaddlePaddle/PP-DocLayoutV3_safetensors),
  exported to ONNX with its reading-order head and converted to fp16. It was
  not retrained.

## In OCR runner

Volunteers fetch the models from this repo, pinned to a commit: browsers
directly, the command-line worker with `mix ocr.fetch_models page-models`
(or on first run), checking each file's SHA-256. The coordinator keeps only
the two label files. Browsers run them with onnxruntime-web on the WASM backend, at about 260 ms
per page for the script model. Browsers and the command-line worker send the
raw per-window outputs, and the coordinator does the vote.

## Licence

Apache-2.0, the licence of the MobileNetV4 weights and of PP-DocLayoutV3.
