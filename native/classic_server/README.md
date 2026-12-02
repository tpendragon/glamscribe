# classic_server — Tesseract / PP-OCRv6 / RapidOCR / Apple Vision behind an OpenAI-style API

Same interface as the other OCR services in this repo, so the Elixir side can reuse its OpenAI client.

- `POST /v1/chat/completions` — OpenAI chat format with one image (`image_url` part, base64 data URL).
  The text prompt is ignored. The request **`model` selects engine + language**.
- `GET /health`, `GET /v1/models`
- Port **8771** (`./run.sh`; override with `PORT=` / `HOST=`).

Response:

```json
{"choices":[{"index":0,"message":{"role":"assistant","content":"line 1\nline 2\n\nnext paragraph"},"finish_reason":"stop"}],
 "usage":{"completion_tokens":123},
 "lines":[{"bbox":[x0,y0,x1,y1],"text":"line 1","conf":0.98}],
 "timing":{"seconds":1.9}}
```

`content` = lines in reading order joined by `\n`; blank line between blocks (Tesseract paragraphs, or
XY-cut blocks for the line-level engines). `usage.completion_tokens` = whitespace-token count.
`lines` are in the same order as `content`, bbox in input-image pixels.

## Model ids

`<engine>:<lang>[:option...]`

| engine | example ids | options |
|---|---|---|
| `tesseract` | `tesseract:eng`, `tesseract:spa+eng`, `tesseract:rus`, `tesseract:ukr`, `tesseract:ara`, `tesseract:urd`, `tesseract:fas`, `tesseract:jpn`, `tesseract:jpn_vert`, `tesseract:chi_tra_vert` | `psm=N`, `oem=N` |
| `ppocrv6` | `ppocrv6:en`, `ppocrv6:es`, `ppocrv6:ru`, `ppocrv6:uk`, `ppocrv6:ar`, `ppocrv6:ur`, `ppocrv6:fa`, `ppocrv6:japan`, `ppocrv6:chinese_cht` | `size=tiny\|small\|medium` (default medium, env `PPOCR_SIZE`) |
| `rapidocr` | same language keys as `ppocrv6` | `size=...` |
| `applevision` | `applevision:en`, `applevision:ru`, `applevision:ja`, `applevision:es+en` | `fast` (default accurate) |

Tesseract takes its own traineddata names (`+` combines). Any tessdata name installed works
(`tesseract --list-langs`). Other engines accept ISO-ish aliases too (`eng`, `rus`, `ara`, `jpn`, `ja`, ...).

### PP-OCRv6 language coverage (PaddleOCR 3.7.0, verified from the installed package)

PP-OCRv6 ships `PP-OCRv6_{tiny,small,medium}_det` and `PP-OCRv6_{tiny,small,medium}_rec`. The **v6
recogniser covers only**: `ch`, `chinese_cht`, `en`, `japan` and Latin-script languages (`es`, `fr`, `de`,
`it`, `pt`, `pl`, `cs`, `tr`, `vi`, ... — PaddleOCR's `LATIN_LANGS` minus `pi`). There is **no v6 model for
Cyrillic, Arabic-script, Devanagari, Korean, Thai, Greek**. For those, both `ppocrv6:*` and `rapidocr:*`
use the **PP-OCRv6 detector + the PP-OCRv5 mobile script recogniser** (this is also what
`PaddleOCR(lang=...)` falls back to, except that it uses the v5 server detector):

| lang key | recogniser |
|---|---|
| `ru`, `uk`, `be` | `eslav_PP-OCRv5_mobile_rec` |
| `bg`, `sr`/`rs_cyrillic`, `mn`, `kk` | `cyrillic_PP-OCRv5_mobile_rec` |
| `ar`, `fa`, `ur`, `ug`, `ps` | `arabic_PP-OCRv5_mobile_rec` |
| `hi`, `mr`, `ne` | `devanagari_PP-OCRv5_mobile_rec` |
| `korean`, `th`, `el`, `ta`, `te` | `<lang>_PP-OCRv5_mobile_rec` |

(Note `PP-OCRv6_tiny_*` supports a smaller language subset than small/medium.)

### Full page vs. cropped region

- Tesseract: `psm` auto — `3` (full layout analysis) for page-like images, `6` (single uniform block) when the
  input looks like a crop (max side < 1000 px or aspect ratio > 2.2 / < 0.3), `5` for vertical CJK crops.
  Tiny crops (< 300 px short side, or < 120 px tall) are upscaled 2×. Force with `:psm=N`.
- PP-OCR / RapidOCR / Vision are detector-based and handle crops natively; reading order for them is
  computed here by a recursive XY-cut over line boxes (columns L→R, R→L for `ar/fa/ur`; vertical CJK
  columns R→L when most boxes are tall).

## Setup (macOS arm64)

```sh
cd native/classic_server
UV_PROJECT_ENVIRONMENT=$PWD/.venv uv sync --managed-python --python 3.12   # paddle group included by default
./run.sh
```

- **Tesseract 5.5.2** comes from devbox (`devbox.json`) (`tesseract` on PATH; set `TESSERACT_CMD` otherwise). The nix
  package bundles the standard `tessdata` (all 129 languages incl. `jpn_vert`, `chi_tra_vert`, `urd`, `fas`;
  LSTM+legacy "standard" models, not `tessdata_best`). To use other models, drop `.traineddata` files in
  `native/classic_server/tessdata/` (gitignored) or set `TESSDATA_PREFIX` — that directory then replaces the builtin one.
- **PaddleOCR 3.7.0 + paddlepaddle 3.3.1** (PyPI has macOS arm64 cp312 wheels). Models download on first use
  to `models/paddlex/` (HuggingFace/BOS). Optional: `uv sync --no-group paddle` for an ONNX-only install.
- **RapidOCR 3.10.0** on onnxruntime: ships ONNX exports of PP-OCRv6 tiny/small/medium det+rec and the
  PP-OCRv5 script recognisers. Models download on first use (modelscope.cn) to `models/rapidocr/`.
- **Apple Vision** via `ocrmac` (macOS only, no model download).
- Caveat: paddlex pulls `opencv-contrib-python` and rapidocr pulls `opencv-python-headless`; both install
  `cv2` into the same place. Works here, but the slim (no-paddle) install avoids the clash.

Env: `PORT`, `HOST`, `TESSERACT_CMD`, `TESSDATA_PREFIX`, `PPOCR_SIZE`, `PADDLE_CPU_THREADS` (10),
`RAPIDOCR_MODEL_DIR`, `RAPIDOCR_TEXT_SCORE` (0.5), `OMP_THREAD_LIMIT` (tesseract threads, 4).

## Container

`Dockerfile` (not built yet): Debian slim + apt tesseract language packs + RapidOCR/onnxruntime only by
default; `--build-arg WITH_PADDLE=1` adds paddlepaddle. Size budget, measured from this venv:
paddle runtime ≈ 425 MB (+ paddlex/modelscope/etc., whole venv ≈ 1 GB) vs onnxruntime ≈ 80 MB +
opencv-headless; model files ≈ 140 MB for either route (medium det+rec + v5 script recs).

## Eval

The numbers below came from an early standalone scorer, since removed. Evals now run through the app: `mix ocr.eval PIPELINE` (see [docs/EVALS.md](../../docs/EVALS.md)). That scorer computed CER = Levenshtein / len(GT) on whitespace-normalised text (Japanese: whitespace removed; markdown markup stripped from GT).

### Results (2026-11-25, M1 Ultra CPU, full pages, CER / seconds per page incl. HTTP)

| category (2 pages each) | tesseract | ppocrv6 (paddle) | rapidocr (onnx) | applevision |
|---|---|---|---|---|
| ar_manuscript | 0.66 / 2.8s | 0.80 / 15.6s | 0.90 / 1.9s | 0.32 / 1.5s |
| en_handwriting | 0.84 / 1.6s | 0.35 / 15.5s | 0.35 / 2.5s | 0.51 / 0.9s |
| en_print | 0.07 / 1.7s | 0.07 / 18.8s | 0.07 / 3.1s | 0.06 / 0.7s |
| en_typescript | 0.16 / 2.8s | 0.09 / 31.9s | 0.09 / 6.0s | 0.09 / 1.0s |
| es_ephemera | 0.38 / 3.2s | 0.21 / 24.3s | 0.09 / 3.9s | 0.12 / 0.8s |
| es_pamphlet | 0.43 / 2.6s | 0.14 / 29.0s | 0.05 / 5.0s | 0.12 / 0.9s |
| es_poster | 0.70 / 1.8s | 0.50 / 23.3s | 0.50 / 3.5s | 0.44 / 0.7s |
| ja_woodblock | 1.00 / 1.7s | 0.28 / 12.1s | 0.16 / 1.7s | 1.00 / 0.5s |
| ru_print | 0.33 / 4.0s | 0.10 / 50.6s | 0.08 / 3.0s | 0.07 / 1.8s |
| ur_print | 0.56 / 1.8s | 0.56 / 16.4s | 0.61 / 1.5s | 0.34 / 0.9s |
| visual | 0.50 / 1.1s | 1.50 / 10.6s | 0.50 / 1.2s | 0.27 / 0.5s |
| **mean (22 pages)** | 0.51 / 2.3s | 0.42 / 22.6s | 0.31 / 3.0s | 0.30 / 0.9s |

Languages: tesseract `ara`/`eng`/`spa+eng`/`jpn_vert+jpn`/`rus`/`urd`; others `ar`/`en`/`es`/`japan`/`ru`/`ur`.
PP-OCR runs use size=medium. CER is reading-order sensitive and is 1.0 for empty output (e.g. Tesseract and
Apple Vision on vertical woodblock Japanese; `visual` has a tiny GT so one page dominates).

Observations:
- RapidOCR and PaddleOCR run the same PP-OCRv6 models, but RapidOCR/onnxruntime is ~7x faster on macOS arm64
  (paddlepaddle has no oneDNN on ARM) and was equal or better on every category. The paddle route is kept for
  reference only.
- The PP-OCRv5 `arabic` recogniser is poor on Naskh manuscripts and Nastaliq Urdu (also drops low-confidence
  lines; see `RAPIDOCR_TEXT_SCORE`). Apple Vision is clearly best there among classic engines.
- Tesseract (standard tessdata) is only competitive on clean single-column English print.
