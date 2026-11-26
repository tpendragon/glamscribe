# docpipe_server: MinerU + Docling page parsing behind an OpenAI-style API

This service wraps two page-mode document parsers. Each one runs its own layout analysis and
returns text in reading order plus block bounding boxes. The Elixir pipeline calls it with the
same OpenAI client it uses for the VLM services.

| Process | Port | `model` values | What runs |
|---|---|---|---|
| mineru | 8772 | `mineru-vlm` | MinerU 4.2.3 / mineru-vl-utils 2.0.9, **MinerU2.5-Pro-2605-1.2B** in two steps (layout, then per-block recognition) on the `mlx-engine` backend (mlx-vlm 0.7.12) |
| docling | 8773 | `docling-standard` | Docling 2.153.0 standard pipeline: docling-layout-heron layout model, TableFormer, **Apple Vision OCR** (ocrmac, language auto-detect), full-page OCR |
| docling | 8773 | `docling-granite` | Docling VlmPipeline with **granite-docling-258M-mlx** (DocTags output, mlx-vlm 0.8.1) |

MinerU and Docling are separate uv projects (`mineru/`, `docling/`), each with its own `.venv`
and its own `uv.lock`. They have to be separate because mineru-vl-utils pins
`mlx-vlm<0.8` and Docling's vlm extra resolves mlx-vlm 0.8.x. They also need different
transformers versions. Both processes run the same `app.py`, and `DOCPIPE_ENGINE` picks which
engine it imports. If a request names a model that the other process serves, the server
returns 400 with a hint pointing at that port.

## Install / run

```sh
U=/nix/store/ipknqjd32qvnp3jj1yn85kqw2sfdqyfa-uv-0.13.9/bin/uv
D=/Users/tpendragon/Projects/ocr_runner/docpipe_server
(cd $D/mineru  && UV_PROJECT_ENVIRONMENT=$D/mineru/.venv  $U sync --frozen --managed-python --python 3.12)
(cd $D/docling && UV_PROJECT_ENVIRONMENT=$D/docling/.venv $U sync --frozen --managed-python --python 3.12)

$D/run.sh both      # both servers in the background, logs in $D/logs/, Ctrl-C stops both
$D/run.sh mineru    # or just one, in the foreground
$D/run.sh docling
```

Models download from Hugging Face on first start, into `~/.cache/huggingface`:
MinerU2.5-Pro-2605-1.2B is 2.3 GB, granite-docling-258M-mlx about 0.5 GB, and the Docling
layout and table models about 0.3 GB. Apple Vision OCR needs no download. Each server preloads
its first model, then reports `"model_ready": true` on `/health`. Inference is serialized with
a lock, since MLX is not thread-safe. Startup takes about 10 s for mineru and 30–45 s for the
first docling request.

Environment overrides: `HOST`, `PORT`, `DOCPIPE_PRELOAD=0`, `MINERU_VLM_REPO`,
`MINERU_BACKEND` (`mlx-engine` on Apple Silicon, `transformers` elsewhere), and `DOCLING_OCR`
(`ocrmac` on macOS, `rapidocr` elsewhere). Off Apple Silicon, `docling-granite` uses the
transformers build of granite-docling.

## API

`POST /v1/chat/completions` takes an OpenAI chat request. The last message carrying an
`image_url` part with a base64 `data:` URL is the page, and prompt text is ignored. The
response looks like this:

```json
{"choices":[{"message":{"role":"assistant","content":"TEXT"},"finish_reason":"stop"}],
 "usage":{"completion_tokens":N},
 "blocks":[{"bbox":[x1,y1,x2,y2],"label":"text","text":"..."}],
 "timing":{"seconds":12.3,"image_size":[w,h]}}
```

* `content` is plain text in the engine's reading order, with blocks separated by blank lines.
  Markdown image links and HTML are stripped. HTML tables are flattened to one line per row
  with cells separated by spaces. MinerU equations stay as LaTeX.
* Each `bbox` is integer pixels in the submitted image, top-left origin. Labels are the
  engine's own: MinerU uses `title`, `text`, `ref_text`, `list_item`, `header`,
  `page_number`, `table`, `equation`, …, and Docling uses `section_header`, `text`,
  `list_item`, `page_header`, `page_footer`, `table`, `caption`, …. Headers, footers and page
  numbers are **kept**, so filter on `label` if you don't want them. Image and chart blocks
  that have no text are dropped.
* `usage.completion_tokens` is an estimate (characters / 4). Neither engine reports token counts.
* `GET /health` returns `{status, engine, models, model_ready}`. `GET /v1/models` is also available.

## Evaluation

`eval.py` uses only the standard library. It posts every `evals/images/*.jpg`, scores the
output against `evals/ground_truth/<id>.md` using the normalization from
`lib/ocr_runner/metrics.ex` (whitespace removed for `ja_*`), and writes `eval_out/`:

```sh
cd $D && python3 eval.py eval_out mineru-vlm docling-standard docling-granite
```

Results are in the table below. Timings were taken on an M1 Ultra while Ollama and mlx-vlm
experiments shared the GPU, so they are noisy.

## Docker

`mineru/Dockerfile` and `docling/Dockerfile` are Linux images and have **not been built**.
Build them from `docpipe_server/` (for example `docker build -f mineru/Dockerfile .`). Linux
has no MLX or Apple Vision, so the containers fall back to the transformers backends and
RapidOCR. On CPU that is much slower and gives different accuracy, so treat the Mac numbers
as Mac-only.
