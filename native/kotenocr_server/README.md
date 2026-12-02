# kotenocr_server

A small HTTP wrapper around the National Diet Library's
[NDL古典籍OCR-Lite](https://github.com/ndl-lab/ndlkotenocr-lite) (NDL Kotenseki OCR-Lite).
It OCRs pre-modern Japanese and classical Chinese material (woodblock prints, manuscripts,
vertical text) on the CPU. The upstream pipeline is RTMDet line detection, then xy-cut reading
order, then PARSeq line recognition, all running as ONNX models on onnxruntime. No GPU is needed.

The API copies the OpenAI chat-completions format so the Elixir pipeline can reuse its OpenAI client.

## Setup

```bash
cd kotenocr_server

# 1. Upstream code + models. The ONNX models (~160 MB) are committed in the upstream repo,
#    so there is no separate model download step.
mkdir -p vendor
git clone https://github.com/ndl-lab/ndlkotenocr-lite.git vendor/ndlkotenocr-lite
git -C vendor/ndlkotenocr-lite checkout 39e076f3807840e44256eb8d0796301192a15b73   # tested commit

# 2. Python deps into native/kotenocr_server/.venv (python 3.12 + uv from devbox)
export UV_PROJECT_ENVIRONMENT=$PWD/.venv
uv sync --frozen
```

**devbox gotchas:**

- devbox exports `UV_PROJECT_ENVIRONMENT=<repo>/.venv`. `run.sh` overrides it.
- `devbox run -- bash -c '...'` re-joins its arguments, so `$PWD` inside the quotes expands at the
  repo root. Do not rely on that pattern.
- If the repo-root `.venv` was not created by devbox's python, `devbox run` stops at an
  interactive "overwrite it? (y/n)" prompt. To avoid it, put devbox's binaries on PATH instead:

```bash
export PATH="$(git rev-parse --show-toplevel)"/.devbox/nix/profile/default/bin:$PATH
```

You only need `vendor/ndlkotenocr-lite/src/` (code, `model/`, `config/`).
Set `KOTENOCR_SRC` if it is somewhere else.

## Run

```bash
./run.sh                     # 127.0.0.1:8770
HOST=0.0.0.0 PORT=8770 ./run.sh
```

The models load at import time, in about 1 s.

## API

`GET /health` returns `{"status":"ok","model":"ndlkotenocr-lite"}`

`POST /v1/chat/completions` takes the OpenAI chat format. The server uses the first `image_url`
content part, which must be a base64 `data:` URL (it also accepts raw base64). Remote URLs are
rejected, and the text prompt and other parameters are ignored.

```json
{"model":"ndlkotenocr-lite","messages":[{"role":"user","content":[
  {"type":"text","text":"(ignored)"},
  {"type":"image_url","image_url":{"url":"data:image/jpeg;base64,..."}}]}]}
```

Response:

```json
{"choices":[{"index":0,"message":{"role":"assistant","content":"夜漁\n張橋\n釣艇..."},"finish_reason":"stop"}],
 "usage":{"prompt_tokens":0,"completion_tokens":31,"total_tokens":31},
 "lines":[{"bbox":[x,y,w,h],"vertical":true,"confidence":0.84,"text":"...","dropped":false}],
 "timing":{"detect_s":0.27,"recognize_s":0.17,"total_s":0.45},
 "image_size":[w,h]}
```

- `content` holds the line texts in reading order, joined with `\n`. Vertical columns run
  right to left, using upstream's xy-cut ordering.
- `completion_tokens` is the number of characters in `content`.
- `lines[].bbox` uses the coordinates of the input image. `confidence` is the detector score.
- A line is marked `dropped` and left out of `content` when its text is mostly `□`, which the
  recogniser emits for illustrations and frame rules.

### Full pages vs. crops

The input can be a full page or a crop from a layout model:

- **Margin:** the image gets a paper-coloured margin, `KOTENOCR_PAD_FRAC=0.05` of its longest side.
- **Small crops:** these are placed on a canvas of at least `KOTENOCR_MIN_CANVAS=1300` px with no
  rescaling. The detector resizes every input to 1280 px, so without the canvas a small crop
  would get huge characters and be split into fragments. The 1300 default was tuned on scans
  about 2000 px wide. For much higher-resolution sources, scale it up in proportion.
- **No lines detected:** if the detector finds no lines and the image is elongated (aspect ≥ 2),
  the whole image is recognised as one line.

### Other environment variables

- `KOTENOCR_REC_WORKERS` (default 4) sets the number of threads for line recognition.
- `KOTENOCR_DROP_UNKNOWN=0` turns off the `□` filter.

Requests are handled one image at a time, under a lock.

## Results on the eval pages

These pages are Edo-period woodblock prints of kanshi, with an illustration on the facing half.

| page | full page CER | right-half crop CER | server time |
|---|---|---|---|
| ja_woodblock__c4a336ce_015 | 0.323 | 0.484 | ~0.45 s |
| ja_woodblock__c4a336ce_030 | 0.417 | 0.389 | ~0.4–0.45 s |

CER is plain character Levenshtein after removing whitespace and `[?]`.

Character recognition is good. Most of the error comes from these sources:

- **Seal impressions** come out as text, e.g. 図書, 一七二, 同一.
- **Author names** in the title column get read in physical column order, while the ground truth
  puts the author after the poem.
- **Glyph forms** are normalised to modern ones: 将, 処 and 徳 instead of 將, 處 and 德, and 々
  instead of 〻.
- **Misreads** are few, e.g. 去→宏, 喬→橋, 翻飛→朔兆, 肯→肖.

## Docker

The `Dockerfile` has not been built. It uses python:3.12-slim with uv, clones upstream at the
pinned commit (models included), and runs uvicorn on port 8770. The image needs only the CPU
build of onnxruntime and works on both arm64 and amd64. Build and run it with:

```bash
docker build -t kotenocr-server .
docker run --rm -p 8770:8770 kotenocr-server
```

## Licence

NDL古典籍OCR-Lite (code and models) is published by the National Diet Library under CC BY 4.0.
See `vendor/ndlkotenocr-lite/LICENCE`.
