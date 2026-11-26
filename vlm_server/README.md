# vlm_server — local OCR vision-language models (mlx-vlm)

This directory serves larger OCR VLMs on Apple Silicon through
[mlx-vlm](https://github.com/Blaizzy/mlx-vlm)'s OpenAI-compatible server (`mlx_vlm.server`,
mlx-vlm 0.8.1 from PyPI, mlx 0.32). The Elixir pipeline talks to it with plain
`POST /v1/chat/completions`.

It is a standalone uv project. Use `./uv.sh` rather than bare `uv`. devbox exports
`UV_PROJECT_ENVIRONMENT=<repo>/.venv`, and the wrapper pins the venv to `vlm_server/.venv`
instead, the same pattern `model_server/` uses.

```sh
cd /Users/tpendragon/Projects/ocr_runner
devbox run -- vlm_server/uv.sh sync            # install (python 3.12, mlx-vlm)
```

devbox's Python plugin may stop with "Virtual environment at <repo>/.venv doesn't use Devbox
Python. Do you want to overwrite it?" If it does, you can skip devbox's init hook by putting
its binaries on PATH directly:
`PATH=$PWD/.devbox/nix/profile/default/bin:$PATH vlm_server/uv.sh sync` (or `vlm_server/run.sh ...`).

## Models

| Key | HF repo (MLX weights) | Base model | Disk | Architecture in mlx-vlm |
|---|---|---|---|---|
| dots.mocr | `mlx-community/dots.mocr-8bit` | `dots-studio/dots.mocr` (3B) | 4.4 GB | `dots_ocr` |
| Chandra OCR 2 | `jefflaporte/chandra-ocr-2-MLX-8bit` | `datalab-to/chandra-ocr-2` (Qwen3.5-4B) | 5.2 GB | `qwen3_5` |
| PaddleOCR-VL 1.6 | `OpenGryd/PaddleOCR-VL-1.6-MLX-16bit` | `PaddlePaddle/PaddleOCR-VL-1.6` (0.9B, bf16) | 1.8 GB | `paddleocr_vl` |

Alternatives that exist on the Hub: `mlx-community/dots.mocr-{bf16,6bit,4bit}`,
`mlx-community/chandra-ocr-2-oQ8` (oMLX mixed quant), `mlx-community/PaddleOCR-VL-1.6-{4,5}bit`.
mlx-community publishes no 8-bit or bf16 build of PaddleOCR-VL 1.6, which is why the table uses
the OpenGryd bf16 conversion. The Chandra conversion keeps the vision tower in bf16 and
quantizes the language model to 8-bit. Chandra's license (modified OpenRAIL-M) restricts
commercial use by organizations above $2M in revenue or funding.

## Starting the server

The server holds **one text-generation model at a time**. `--model` preloads a model at
startup; `/health` reports `"model_ready": true` when it is loaded. Every request carries a
`model` field. If that field names a different model from the one loaded, the server unloads
the current model and loads the requested one inside that request, which adds a few seconds
plus the download time on first use. You can therefore start the server once and switch
models per request, but alternating models between requests thrashes the cache. Run one
server per model on different ports if you need several models at once. `POST /unload` frees
the loaded model.

```sh
cd /Users/tpendragon/Projects/ocr_runner
# dots.mocr
devbox run -- vlm_server/uv.sh run mlx_vlm.server --host 127.0.0.1 --port 8080 --model mlx-community/dots.mocr-8bit
# Chandra OCR 2
devbox run -- vlm_server/uv.sh run mlx_vlm.server --host 127.0.0.1 --port 8080 --model jefflaporte/chandra-ocr-2-MLX-8bit
# PaddleOCR-VL 1.6
devbox run -- vlm_server/uv.sh run mlx_vlm.server --host 127.0.0.1 --port 8080 --model OpenGryd/PaddleOCR-VL-1.6-MLX-16bit
# or the helper: devbox run -- vlm_server/run.sh <model-id>      (HOST/PORT env overrides; default model is Chandra)
```

The models need no `--trust-remote-code` because all three architectures are implemented
natively in mlx-vlm. Useful flags:

- `--max-pixels N` / `--min-pixels N` set server-wide image-size defaults. A request can override them.
- `--max-tokens` sets the server default for `max_tokens`.
- `--log-level`.

Endpoints: `GET /health`, `GET /v1/models`, `POST /v1/chat/completions`, `POST /unload`.

## Request format

```json
POST http://127.0.0.1:8080/v1/chat/completions
{
  "model": "mlx-community/dots.mocr-8bit",
  "messages": [{"role": "user", "content": [
    {"type": "image_url", "image_url": {"url": "data:image/jpeg;base64,<...>"}},
    {"type": "text", "text": "<prompt from prompts/*.txt, verbatim>"}
  ]}],
  "temperature": 0,
  "max_tokens": 4096,
  "stream": false
}
```

- Put the image part first and the text part second. Every model's reference code orders the message that way.
- Do not send a system message.
- The optional per-request fields `max_pixels`, `min_pixels`, `resize_shape` and `repetition_penalty` are mlx-vlm extensions.
- The response is standard OpenAI: `choices[0].message.content` and `usage.{prompt_tokens,completion_tokens}`. It also carries an mlx-vlm `timings` object with `prompt_ms`, `predicted_per_second` and `peak_memory`.
- `scripts/ocr_request.py` is a stdlib-only client that sends this request for a list of images and saves the outputs and timings. An empty prompt file sends the image only. `--top-k`, `--repetition-context-size` and `--enable-thinking` pass the corresponding fields.

## Prompts (`prompts/*.txt`, verbatim)

Send each file's contents byte-for-byte; do not add or strip newlines.

| File | Model | Source |
|---|---|---|
| `dots_mocr_layout_all_en.txt` | dots.mocr | `prompt_layout_all_en` in `dots_mocr/utils/prompts.py`. It is identical to `dots_ocr/utils/prompts.py` in rednote-hilab/dots.ocr. The file ends with a newline, as in the source. |
| `dots_mocr_ocr.txt` | dots.mocr | `prompt_ocr`: `Extract the text content from this image.` |
| `dots_mocr_layout_only_en.txt` | dots.mocr | `prompt_layout_only_en` (bboxes and categories, no text). Not tested. |
| `chandra_ocr_layout.txt` | Chandra 2 | `OCR_LAYOUT_PROMPT` (`prompt_type="ocr_layout"`, Chandra's default) from datalab-to/chandra `chandra/prompts.py`, with its f-string variables rendered. |
| `chandra_ocr.txt` | Chandra 2 | `OCR_PROMPT` (`"ocr"`), the same HTML output without bboxes. Not tested. |
| `paddleocr_vl_ocr.txt` | PaddleOCR-VL | `OCR:` (no trailing newline). |
| `paddleocr_vl_spotting.txt` | PaddleOCR-VL | `Spotting:`, which returns text lines with location tokens. |

PaddleOCR-VL's other task prompts are `Table Recognition:`, `Formula Recognition:`,
`Chart Recognition:` and `Seal Recognition:`.

## Output formats and coordinate systems

### dots.mocr with `prompt_layout_all_en`

The output is a JSON array, not wrapped in an object. Elements come in reading order. Each
element has `bbox: [x1, y1, x2, y2]`, a `category` (`Caption`, `Footnote`, `Formula`,
`List-item`, `Page-footer`, `Page-header`, `Picture`, `Section-header`, `Table`, `Text` or
`Title`) and a `text` field. `Picture` elements have no `text`. Table text is HTML, formula
text is LaTeX, and all other text is Markdown.

```json
[{"bbox": [573, 123, 1425, 178], "category": "Page-header", "text": "UNITED STATES INTERNAL REVENUE."},
 {"bbox": [763, 187, 1238, 256], "category": "Title", "text": "LICENSE."},
 {"bbox": [115, 115, 1975, 1564], "category": "Picture"}]
```

**Coordinates are absolute pixels of the resized image that the model saw.** They are not
normalized. The processor applies Qwen2-VL `smart_resize` with factor 28, `min_pixels=3136`
and `max_pixels=11289600` (the dots.ocr defaults):

1. Round each side to a multiple of 28.
2. If the area is larger than `max_pixels`, scale it down, keeping the aspect ratio.

At the defaults a 2000×1598 page is fed at about 1988×1596, so the coordinates are almost
original pixels. With `"max_pixels": 1003520` in the request, the same page becomes about
1120×896 and the bboxes follow that size. I verified this: the maximum x dropped from 1975 to
1065.

To map a bbox back to the original image, recompute `(h', w') = smart_resize(h, w, 28,
min_pixels, max_pixels)` and multiply x by `w / w'` and y by `h / h'`. dots.ocr does the same
in `post_process_cells` in `layout_utils.py`.

### dots.mocr with `prompt_ocr`

The output is plain Markdown-ish text with no bboxes. Page headers and footers are
deliberately omitted.

### Chandra OCR 2 with `ocr_layout`

The output is a sequence of HTML `<div>` layout blocks in reading order:

```html
<div data-bbox="65 195 950 550" data-label="Text"><p>This License is granted to <u>J. O. Simmons</u>, ...</p></div>
<div data-bbox="62 330 423 508" data-label="Image"><img alt="A black and white reproduction of a painting ..."/></div>
```

`data-bbox` is `x0 y0 x1 y1` **normalized 0–1000** relative to the image's width and height.
Convert with `x * W / 1000` and `y * H / 1000`; Chandra's `parse_layout` does this with
`BBOX_SCALE = 1000`. Because the coordinates are normalized, they do not depend on the server's
resizing. Labels are `Caption`, `Footnote`, `Equation-Block`, `List-Group`, `Page-Header`,
`Page-Footer`, `Image`, `Section-Header`, `Table`, `Text`, `Complex-Block`, `Code-Block`,
`Form`, `Table-Of-Contents`, `Figure`, `Chemical-Block`, `Diagram`, `Bibliography` and
`Blank-Page`.

The text inside a block is HTML: `<p>`, `<br/>`, `<b>`, `<u>`, `<del>`, `<sup>`,
`<math>` and tables. Strikeouts become `<del>` and insertions become `<sup>`. Image
blocks carry a description in `alt`, which you should drop for plain-text OCR.

The server keeps native resolution because the processor's `longest_edge` is 16.7M px with a
patch-32 grid. Chandra's own client caps pages at 3072×2048 (`scale_to_fit`, grid 28). Pages up
to 2000 px are within that cap; for bigger scans, pass `max_pixels` of about 6.3M.

### PaddleOCR-VL 1.6

`OCR:` returns plain text lines with no bboxes. It is designed for element-level crops; the
official pipeline runs PP-DocLayout first.

`Spotting:` returns one line per text line, followed by 8 location tokens that form a
quadrilateral (x1 y1 x2 y2 x3 y3 x4 y4, clockwise from top-left). The values are
**normalized 0–1000**:

```
Carl Van Doren<|LOC_155|><|LOC_36|><|LOC_317|><|LOC_36|><|LOC_317|><|LOC_52|><|LOC_155|><|LOC_52|>
```

**Resizing:** this conversion's processor uses `max_pixels=4064256` with a patch-14/merge-2
grid, so test pages are fed at native size (about 4000 image tokens). The per-request
`max_pixels` and `min_pixels` fields are **ignored** for `paddleocr_vl` in mlx-vlm 0.8.1:
the token count did not change. Paddle recommends about 1.0M px for OCR and about 1.6M for
spotting, so to follow that advice, resize the image on the client before sending it.

## Measured results (M1 Ultra, 2026-11-25)

All runs used `temperature: 0`, `max_tokens: 4096` and native resolution, with one request at
a time. Timings vary by about 2× because other GPU jobs (Ollama) were running on the machine.
"Prefill" covers the vision encoder plus the prompt.

| Model / prompt | s/page (5 test pages) | Prefill | Decode |
|---|---|---|---|
| dots.mocr layout | 17–76 s (median ≈ 49) | 14–24 s | 21–164 tok/s (contended) |
| dots.mocr layout, `max_pixels=1003520` | 17–19 s | 3–4.5 s | — |
| dots.mocr `prompt_ocr` | 16–49 s | 13–22 s | 120–160 tok/s |
| Chandra 2 `ocr_layout` | 10–29 s (median ≈ 20) | 3–6.5 s | 60–88 tok/s |
| PaddleOCR-VL `OCR:` | 8–18 s (median ≈ 13) | 6–8 s | 72–137 tok/s |

At native resolution, dots.mocr's vision encoder is slow in MLX: about 4k image tokens take
15–24 s. Pass `max_pixels` of about 1–2.5M to make it practical.

Quality on the five eval pages, judged by eye against `evals/ground_truth`:

- **Chandra 2 is the best overall.**
  - Handwritten 1865 license: near-complete, including "No. 48" and underlined fill-ins. "Kipworths" is a misreading of Skipwiths.
  - Typescript: excellent. It also captured the handwritten edits ("took quarters" and "lately" as insertions, the original words in `<del>`).
  - Russian print: good, with an image description per illustration.
  - Arabic manuscript: fair to good.
  - Japanese woodblock: correct, apart from "張騫" for the 張喬 in the ground truth.
- **dots.mocr is good on English and Japanese and weak on Arabic.**
  - Handwritten license: good, with one wrong date ("Augt 21").
  - Typescript: good, but misses the handwritten corrections ("Discussed" instead of "Discovered").
  - Russian print: **failed**. The model looped on dot leaders ("СВИНОВОДЧЕСКИЙ . . . .") until it hit `max_tokens`, with both prompts and with `repetition_penalty` 1.05. Run layout or crops with a token cap and truncate repeated runs.
  - Arabic manuscript: many character errors.
  - Japanese woodblock: mostly right, but dropped "釣艇去悠〻 煙波" in layout mode.
- **PaddleOCR-VL on whole pages: good on clean typescript, poor elsewhere.**
  - Handwritten license: many errors ("Kitchwith", "Saguena", "Davenport dollars").
  - Russian print: skipped the captions and made many character errors.
  - Arabic manuscript: poor.
  - Japanese woodblock: good.
  - Spotting gives clean per-line quadrilaterals.

## OvisOCR3 (ATH-MaaS/OvisOCR3, 0.8B, Apache-2.0)

Fine-tune of Qwen3.5-0.8B (`qwen3_5`, native in mlx-vlm). No trusted MLX build on the Hub, so it
was converted locally (bf16, no quantization, 1.7 GB) from HF revision `5b25238`:

```sh
cd /Users/tpendragon/Projects/ocr_runner
vlm_server/uv.sh run --frozen python -m mlx_vlm convert --hf-path ATH-MaaS/OvisOCR3 \
  --revision 5b252386ba615bd464a5a26597560eaba87dae5c \
  --mlx-path vlm_server/models/OvisOCR3-mlx-bf16 --dtype bfloat16
PORT=8084 vlm_server/run.sh "$PWD/vlm_server/models/OvisOCR3-mlx-bf16"
```

Send the absolute model path as `model`. The chat template defaults to non-thinking
(`<think>\n\n</think>`), matching the card's `enable_thinking=False`. The card's settings are
`temperature 0`, `min_pixels 448²`, `max_pixels 2880²`; our ≤2000 px pages fit, so the server
default (native resolution) is fine.

Prompts, copied verbatim from the repo's `prompts/` (no trailing newline):

| File | Output |
|---|---|
| `ovisocr3_plain_ocr.txt` | Plain text, no markup/bboxes |
| `ovisocr3_document_markdown.txt` | Markdown in reading order; tables as HTML `<table>`, formulas LaTeX, figures as `<img src="images/bbox_l_t_r_b.jpg" />` |
| `ovisocr3_document_structured.txt` | JSON array of `{bbox, category, content}` (24 categories, e.g. `text`, `doc_title`, `table`, `header`) |
| `ovisocr3_document_layout.txt` | JSON array of `{bbox, category}` only |
| `ovisocr3_region_ocr.txt` | Text inside `{target_region}` (replace literally with compact JSON `[x1,y1,x2,y2]`) |
| `ovisocr3_word_spotting.txt` | JSON array of `{bbox, text}` per word |

All bboxes are `[left, top, right, bottom]` integers **normalized 0–1000** to the supplied image
(crop-relative for crops). The card's Markdown post-processing: strip, drop
`<img src="images/bbox_` blocks, then trim repeated tails (`_clean_truncated_repeats`).

Measured 2026-11-25 (M1 Ultra, shared GPU), 6 eval pages + one crop each (IIIF region
x 3–97 %, y 15–50 %, `!1600,1600`). CER is whitespace-normalized after stripping markup; crop CER is
measured against the best-matching GT substring. Script and outputs:
`/private/tmp/claude-501/-Users-tpendragon-Projects-ocr-runner/a10ed61d-a017-41b6-9437-7ff67e2bd8b8/scratchpad/ovis_eval.py` (temporary scratch dir).

| Page | plain page | plain crop | markdown page | markdown crop |
|---|---|---|---|---|
| en_typescript | 0.079 | 0.036 | 0.090 | 0.033 |
| en_handwriting | 0.255 | 0.043 | 0.229 | 0.051 |
| ru_print | loop (0.012 with `repetition_penalty: 1.05`) | 0.093 | 0.014 | 0.104 |
| ar_manuscript | 0.233 | loop (rp 1.05 does not fix it) | 0.773 (adds harakat) | 0.265 |
| es_poster | 0.130 | 0.000 | 0.139 | 0.025 |
| zh_toc | 0.035 | 0.105 | 0.322 (dot leaders kept) | 0.373 |

Speed: prefill 0.2–0.8 s (~3k image tokens for a whole page), decode 80–125 tok/s, 1–13 s per
page when it does not loop. Like dots.mocr, it can loop on dot leaders or on Arabic crops, so
send `max_tokens` and `repetition_penalty: 1.05`, and check `finish_reason`.

## LightOnOCR-3 (lightonai, Apache-2.0)

The newest LightOnOCR is version 3, released 2026-10-06/07 in three sizes:
`lightonai/LightOnOCR-3-4B` and `-0.8B` (Qwen3.5 architecture, `qwen3_5` in mlx-vlm), and
`lightonai/LightOnOCR-3-1B` (the LightOnOCR-2 Pixtral + Qwen3 architecture, `mistral3` in
mlx-vlm). All three run natively in mlx-vlm 0.8.1 and need no remote code. The card recommends the 4B "for most OCR tasks",
and it was the best of the three on our pages. The Hub's MLX builds are third-party, and
`mlx-community/LightOnOCR-3-1B-mlx-8bit` is a broken 7 GB upload, so the script converts the official
weights locally to 8-bit, keeping the vision tower in bf16, under `vlm_server/models/`, which is git-ignored:

```sh
cd /Users/tpendragon/Projects/ocr_runner
devbox run -- vlm_server/run_lightonocr.sh          # 4B, converts on first run (9 GB download → 4.9 GB), port 8082
devbox run -- vlm_server/run_lightonocr.sh 0.8B     # 0.8B (1.7 GB → 1.0 GB)
PORT=8082 devbox run -- vlm_server/run.sh lightonai/LightOnOCR-3-1B   # 1B, raw bf16 (2 GB)
```

Send the absolute model path as `model`, for example `/Users/tpendragon/Projects/ocr_runner/vlm_server/models/LightOnOCR-3-4B-mlx-8bit`.
The chat template defaults to non-thinking, which matches the card. You can also send `"enable_thinking": false`.

**Prompts.** The card defines only two prompts and says other instructions are out of distribution:

| File | Mode | How to send |
|---|---|---|
| `lightonocr_transcribe.txt` (empty) | transcription: full page as Markdown, tables as HTML | **image only**. Omit the text part. `scripts/ocr_request.py` does this when the prompt file is empty |
| `lightonocr_grounding.txt` (`grounding`) | grounding: blocks with label and bbox | image part, then the text part `grounding` |

The card's settings are `temperature 0.2, top_p 0.9` for the 4B and greedy for the 1B, with pages at a
**2048 px longest edge**. We used `temperature 0`. The processor feeds native resolution
(patch 16, merge 2), so a 2000 px page becomes about 3k image tokens and a 1600 px crop becomes 0.6–2k.

**Output format.** Transcription returns Markdown with HTML `<table>` for tables. Grounding
puts a placeholder before each block:

```
![title](227,64,890,127) *A Recently Discovered Letter of the American Revolution.*

![text](150,166,949,581) Washington's crossing the Delaware ...
![image](98,727,168,831) stamp "U.S. INTERNAL REVENUE 25 CENTS"
![table](0,0,999,998) <table><tr><td>一、阶级成份档案</td><td>……</td><td>(49)</td></tr>...</table>
```

The bbox is `x1,y1,x2,y2`, **normalized 0–1000 to the image you sent** (crop-relative for crops).
I spot-checked it against the page images. Labels are `text title list header footer page_number footnote caption formula code
table image chart header_image footer_image aside_text`. A trailing `+` marks a continuation
block. The card shows a newline after the placeholder, but under mlx-vlm the text usually follows
on the **same line** after a space, so parse with `^!\[([a-z_]+\+?)\]\((\d+),(\d+),(\d+),(\d+)\)\s*`.
`image` blocks contain a description and `chart` blocks contain a data table. Drop both for plain OCR.
Grounding keeps dot leaders in TOCs.

## Nemotron 3.5 Parse (nvidia, OpenMDW-1.1)

`nvidia/Nemotron-3.5-Parse` was released on HF on 2026-10-17. It is the newest NVIDIA document
parser and supersedes `NVIDIA-Nemotron-Parse-2.0` and `-v1.2`. `nvidia/nemotron-ocr-v2` is a separate
detector+recognizer pipeline, not a VLM. The model has 0.63B parameters: a C-RADIOv4 vision encoder and a 10-layer mBART causal-prefix
decoder. **License: OpenMDW-1.1** (permissive, commercial use allowed). The tokenizer is MIT, and the license is
not the NVIDIA Open Model License. NVIDIA lists only Linux/CUDA (Transformers, vLLM, NIM at
build.nvidia.com), but mlx-vlm 0.8.1 implements the architecture natively (`nemotron_parse_v3_5`),
so it runs on Mac with no CUDA and no remote code. We use the bf16 MLX conversion
`geoHeil/Nemotron-3.5-Parse-MLX-bf16`. It is 1.3 GB and comes with a published parity report against Transformers.
The 8-bit build shifts coordinates.

```sh
devbox run -- vlm_server/run_nemotron_parse.sh      # port 8083, model geoHeil/Nemotron-3.5-Parse-MLX-bf16
```

**Request.** Send the image part and then the task prompt as the text part, verbatim, with no newline.
The chat template just concatenates the prompt; the server adds the image and no BOS. Use the card's decoding:

```json
{"model": "geoHeil/Nemotron-3.5-Parse-MLX-bf16", "temperature": 0, "top_k": 1,
 "repetition_penalty": 1.1, "repetition_context_size": 0, "max_tokens": 8744, ...}
```

| File | Prompt (verbatim from the card) |
|---|---|
| `nemotron_parse_full.txt` | `</s><s><predict_bbox><predict_classes><output_markdown><predict_text_in_pic>` (the default; **use this one**) |
| `nemotron_parse_text_only.txt` | `</s><s><no_bbox><no_classes><output_plain><predict_text_in_pic>` |
| `nemotron_parse_layout_only.txt` | `</s><s><predict_bbox><predict_classes><output_no_text><predict_no_text_in_pic>` |

The text-only prompt scrambled the reading order on the two-column Russian page: CER was 0.22, against 0.017 with the full
prompt. Use the full prompt and strip the tags.

**Output format.** Each block is `<x_X1><y_Y1>text<x_X2><y_Y2><class_C>`, with blocks separated by blank lines:

```
<x_0.1455><y_0.0297>Carl Van Doren 41 Central Park West New York<x_0.3906><y_0.0859><class_Page-header>
<x_0.0928><y_0.7172><x_0.1992><y_0.8227><class_Picture>
```

Coordinates are floats in **0–1, normalized to the image content** ("content-normalized"). The
image is downscaled to fit 2048×1664 (H×W), never upscaled, and padded at the bottom and right, but
coordinates exclude the padding. Multiply x by the original W and y by the original H.
The coordinate and class tokens are ordinary tokens, so they survive the server's
`skip_special_tokens`. Classes are `Text Title Section-header List-item TOC Bibliography Footnote
Page-header Page-footer Picture Formula Code Table Caption Chart`. Block text is Markdown, tables
are LaTeX-ish or HTML, and `Picture` blocks may contain the text found inside the picture. NVIDIA's
postprocessor (`nemotron_parse/` and `postprocessing.py` in the HF repo) converts output to Markdown, HTML, or JSON.
The ParseBench "double/triple pass" re-parses Table and Chart crops, which is client-side logic.

## LightOnOCR-3 vs Nemotron 3.5 Parse: measured 2026-11-25 (M1 Ultra, shared GPU)

The test set was 4 eval pages plus `zh_toc__e762a83c_002`, the mimeographed Chinese TOC, and one 1600 px IIIF paragraph crop for each.
CER is computed after stripping grounding tags and markup, using the normalization in `lib/ocr_runner/metrics.ex`; CJK text has whitespace removed.
Crop CER is measured against the best-matching GT substring and divided by the hypothesis length. "TOC rows" counts the 13 GT entries whose
page number and text (CER ≤ 0.15) were both recovered.

| CER (page) | LO-3-4B text | LO-3-4B grounding | LO-3-1B text | LO-3-0.8B text | Nemotron full |
|---|---|---|---|---|---|
| en_typescript | 0.051 | 0.079 | 0.066 | 0.079 | 0.123 |
| en_handwriting | 0.237 | 0.199 | 0.212 | 0.211 | 0.249 |
| ru_print | 0.028 | 0.077 (adds image descriptions) | **0.009** | 0.014 | 0.017 |
| ar_manuscript | 0.149 | 0.132 | **0.119** | 0.145 (grounding loops to `max_tokens`) | 0.392 |
| zh_toc | **0.017** | dot leaders kept | 0.210 | leaders kept | 0.125 |
| zh_toc rows | 12/13 | **13/13** | 0/13 | 11/13 | 5/13 |
| crop CER (ts/hw/ru/ar) | .002/.037/.004/.180 | .005/.037/.004/.195 | .024/.037/.022/.178 | .027/.057/.001/.183 | .048/.124/.022/.571 |

- **Tables.** Neither model emits a `<table>` for the whole TOC page; both treat it as text lines. On the
  cropped TOC region, LightOnOCR-3-4B returns a clean HTML table with columns for entry, leaders, and page in both modes.
  Nemotron returns one `Text` block with many character errors (废龙 for 照片, 宗引 for 索引).
- **Speed.** Nemotron: 5–28 s/page (median ≈ 11), crops 1–6 s, decode 130–190 tok/s, prefill
  2–12 s. LightOnOCR-3-4B 8-bit: 14–62 s/page (median ≈ 23), crops 5–22 s, decode 32–44 tok/s,
  prefill 5–11 s. bf16 decodes at 23 tok/s. The 1B (bf16) and the 0.8B (8-bit) take 7–25 s/page and decode at about 90 tok/s.
- The 0.8B looped on the Arabic page in grounding mode. As with the other small models, send `max_tokens`
  and check `finish_reason`.

## Cairo Genizah Hebrew Qwen3-VL-8B (isaacmg, Apache-2.0 adapters)

These checkpoints come from the Cairo Genizah AI project (Oct 2026; write-up at medium.com/deep-data-science,
"Transcribing the Cairo Genizah with multi-modal AI"; code at github.com/AIStream-Peelout/historical-document-analysis,
with the cairogenizah.ai site in github.com/AIStream-Peelout/genizah_search). They read handwritten Hebrew-script manuscripts
in Hebrew, Aramaic and Judaeo-Arabic. The HF repos hold **PEFT LoRA adapters, not merged weights**: QLoRA, r16/α16, on
every language-model and vision-tower block, with the merger frozen, on `Qwen/Qwen3-VL-8B-Instruct` (trained against the
unsloth bnb-4bit build). Each repo's root holds the *latest* step, so pin the card's canonical revision:

| ckpt | revision (step) | profile (card) |
|---|---|---|
| `isaacmg/qwen3-vl-8b-hebrew-v21b-ckpt` | `6724c32cd0f6296223978ae69635fc782d2dbb03` (1200, flagship; root is step 1700) | religious/literary best, CER\* 0.165; PGP documentary 0.177 |
| `isaacmg/qwen3-vl-8b-hebrew-v22a-ckpt` | `f1ad6300b7941641aeb84b4f249e197cc0c56d7e` (1300 = root) | pilot: documentary/Judaeo-Arabic best, 0.164; religious 0.186 |

License: Apache-2.0 for the adapters. The cards add that training images and transcriptions belong to NLI KTIV, the Princeton
Geniza Project and the holding institutions, ask you to credit KTIV and PGP, and describe the release as "for research
on HTR". The authors' Space calls the models experimental: "invents plausible words where the page is damaged, sometimes
repeats itself".

**Build** (the same recipe as the authors' `eval_harness/merge_ckpt_generic.py` + `hard_eval_ckpt.sh`). Merge in a separate
venv (torch 2.15, transformers 4.57.6, peft 0.22) with `PeftModel.from_pretrained(...).merge_and_unload()` into bf16, save
the base processor, and copy the adapter's `preprocessor_config.json` (`min_pixels 6_500_000`, `max_pixels 7_000_000`).
Then run `python -m mlx_vlm convert --hf-path <merged> --mlx-path vlm_server/models/qwen3-vl-8b-hebrew-<v>-mlx-8bit -q --q-bits 8`.
That gives 9.2 GB per ckpt in `vlm_server/models/`, which is git-ignored. The authors evaluate exactly this 8-bit MLX conversion.
The merge script is `scripts/merge_genizah_lora.py <adapter_dir> <out_dir>`. Run it with the merge venv's python, not this project's. It needs the 17 GB base in the HF cache and about 35 GB RAM:

```sh
hf download isaacmg/qwen3-vl-8b-hebrew-v21b-ckpt --revision 6724c32cd0f6296223978ae69635fc782d2dbb03 --exclude 'last-checkpoint/*' --local-dir /tmp/v21b
<merge-venv>/bin/python -I vlm_server/scripts/merge_genizah_lora.py /tmp/v21b /tmp/v21b-bf16
```

```sh
PORT=8085 vlm_server/run.sh /Users/tpendragon/Projects/ocr_runner/vlm_server/models/qwen3-vl-8b-hebrew-v21b-step1200-mlx-8bit
# model field: that absolute path, or .../qwen3-vl-8b-hebrew-v22a-step1300-mlx-8bit (the server swaps models per request)
```

**Input.** Send one whole page image (full page or a crop; training also had section and line crops with the same prompt).
The processor **upscales every image to 6.5–7 MP**, which gives about 6,500 image tokens no matter what you send. A 2000 px
page and a 1600 px crop cost the same.

**Prompts** (verbatim, no trailing newline; copied from `src/finetuning/qwen_hebrew/prompts.py` and `spaces/genizah_reader/reader_core.py`):

| File | Use |
|---|---|
| `genizah_qwen_fragment_transcribe.txt` | `FRAGMENT_TRANSCRIBE_PROMPT`: the prompt every transcription training row (page, section, line) was built with, and the Space's "transcribe" task. **Use this one.** |
| `genizah_qwen_script_neutral.txt` | `SCRIPT_NEUTRAL_PROMPT`: production reader since 2026-10-25 (same text with the script clause neutralised) |
| `genizah_qwen_lines_bbox.txt` | `_GROUNDED_PROMPT`: JSON array `[{"text", "bbox_2d": [x1,y1,x2,y2]}]`, boxes **normalised 0–1000** to the image |

The output is plain text in reading order, usually one manuscript line per line. `[?]` marks unclear characters and `[...]` marks damage.
There are no bboxes unless you use the lines prompt. The authors decode at T=0.1/top_p 0.95 with a loop-stopper; production
uses `max_tokens 1200` and one retry at T=0 when the read fails. We used T=0 and `max_tokens 4096`.

**Measured 2026-11-25** (M1 Ultra, GPU shared with other evals). CER is whitespace-normalised Levenshtein / GT length, with `[?]`/`[...]` and markdown
stripped. Niqqud-stripped CER was identical (±0.001) because no output or GT is vocalised. Crops are IIIF `!1600,1600`: the med_hebrew
crop holds the whole text block, and the print crops (y 15–50 %) are scored against the best-matching GT substring. Kraken numbers are from `htr_server`.

| page | v21b page / crop | v22a page / crop | best Kraken (page) |
|---|---|---|---|
| med_hebrew (15th-c. semi-cursive) | **0.204** / 0.213 | 0.224 / 0.220 | 0.302 (`hebrew+genizahseg`) |
| he_print letterpress | 0.065 / 0.067 | **0.039** / 0.066 | 0.129 |
| he_print typewriter | 0.081 / 0.083 | **0.071** / 0.086 | 0.317 |
| geniza ENA 2804.10 c1 (literary autograph, 1051) | 0.211 | **0.205** | 0.381 |
| geniza ENA 2804.10 c2 (image stored upside down) | loop (7.3) → **0.218** rotated 180° | loop, loops rotated too | 0.767 |
| geniza ENA NS 18.33 (Halevi letter, Judaeo-Arabic) | 0.506 | **0.468** | 0.718 |
| geniza ENA NS 38.12 (deed; GT is mostly `[?]`, so not scorable) | 0.997 | loop (9.4) | 0.97 |

**Speed:** 40–135 s per page. Prefill of about 6.5k tokens takes 14–49 s, decode runs at 15–25 tok/s on the contended GPU, and loops run to 290–380 s.
**Memory:** peak 11.8 GB (MLX `peak_memory`); the server process RSS is about 11 GB.

**Failure modes:**
- **Loops.** Both ckpts loop at T=0 on upside-down images: one short line repeated until `max_tokens`. v22a also looped on
  the faint deed and on the rotated page; v21b did not. `repetition_penalty: 1.05` stopped v22a's deed loop
  (it finished normally) but not the rotated-page loop. Send `max_tokens` of about 1200, check `finish_reason`, and truncate
  repeated tails (the authors' `looping()`: a 24-char tail occurring 6 or more times). Rotate pages upright before sending.
- **Glyph confusions.** On the Italian semi-cursive page both ckpts read alef as mem throughout (מויב, ברושיה ברמ אלהים מה השמים)
  and drop abbreviation marks.
- **No canonical interpolation seen.** Genesis 1:1 and Deut 34:12 were transcribed literally, misreadings included, not
  restored. On damaged documentary pages the models still emit plausible words (deed: fluent formulae where the GT has `[?]`),
  so treat unconfirmed text as a guess.
- Lines prompt (v22a, med_hebrew page): valid JSON with one element per line and boxes on the right lines (text block at
  x 403–878/1000). CER was 0.224, the same as plain transcription, at 110 s.
- Print pages: v22a keeps headings, item letters and quotes better. Both join or split lines differently from the GT's
  paragraph convention, which costs nothing because CER is whitespace-normalised.

**Recommendation:** use v21b as the default Hebrew-manuscript reader (literary and bookhands, fewer loops). Use v22a for
documentary and Judaeo-Arabic letters and Hebrew print, but only with a loop guard. Both clearly beat Kraken+BiblIA on every
page. They are slow (≈1–2 min/page), so pair them with Kraken (`kraken:hebrew+genizahseg`) when you need line geometry, or
use the lines prompt.
