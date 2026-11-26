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

## Results (M1 Ultra, 2026-11-25)

CER is the mean per category (capped at 9.99 per page). s/page is wall-clock per request, and GPU sharing makes it noisy. Some pages were added to evals/ while the runs were in progress, so the table covers only the 32 pages that all three pipelines saw. The mineru-vlm row was taken after the repetition fix; the Docling rows were taken before the loop-collapse regex existed.

| category | mineru-vlm CER / s | docling-standard CER / s | docling-granite CER / s |
|---|---|---|---|
| ar_manuscript | 0.638 / 32.6 | 1.000 / 9.3 | 1.000 / 87.7 |
| en_handwriting | 0.249 / 15.9 | 0.796 / 3.3 | 0.943 / 44.4 |
| en_print | 0.045 / 22.1 | 0.057 / 3.0 | 0.179 / 9.8 |
| en_typescript | 0.085 / 23.0 | 0.137 / 3.6 | 0.110 / 9.7 |
| es_ephemera | 0.158 / 10.1 | 0.393 / 2.9 | 0.545 / 7.8 |
| es_pamphlet | 0.007 / 23.7 | 0.080 / 2.5 | 1.458 / 59.3 |
| es_poster | 0.523 / 13.5 | 0.562 / 3.1 | 0.722 / 12.4 |
| ja_woodblock | 0.263 / 9.7 | 1.000 / 3.3 | 1.000 / 6.8 |
| med_enm | 0.494 / 23.7 | 0.768 / 3.3 | 1.000 / 104.4 |
| med_greek | 0.589 / 21.5 | 0.885 / 3.9 | 0.993 / 101.0 |
| med_hebrew | 0.982 / 49.9 | 0.985 / 3.1 | 1.000 / 94.7 |
| med_latin | 0.335 / 8.3 | 0.624 / 3.0 | 0.864 / 5.4 |
| ru_print | 0.069 / 42.6 | 0.054 / 4.7 | 0.838 / 56.2 |
| table_es | 0.315 / 44.9 | 0.359 / 8.1 | 0.367 / 15.0 |
| table_zh | 0.420 / 12.8 | 0.637 / 5.2 | 1.064 / 55.0 |
| ur_print | 0.347 / 29.7 | 0.970 / 2.8 | 1.000 / 56.6 |
| visual | 0.500 / 3.0 | 0.250 / 2.8 | 0.500 / 3.3 |
| zh_toc | 0.138 / 16.6 | 0.760 / 3.2 | 1.000 / 2.2 |
| ALL | 0.307 / 21.9 | 0.543 / 4.0 | 0.785 / 34.6 |

| category | mineru-vlm bow_f1 | docling-standard bow_f1 | docling-granite bow_f1 |
|---|---|---|---|
| ar_manuscript | 0.121 | 0.000 | 0.000 |
| en_handwriting | 0.603 | 0.100 | 0.088 |
| en_print | 0.980 | 0.972 | 0.892 |
| en_typescript | 0.956 | 0.919 | 0.930 |
| es_ephemera | 0.904 | 0.727 | 0.473 |
| es_pamphlet | 0.994 | 0.992 | 0.577 |
| es_poster | 0.980 | 0.946 | 0.938 |
| ja_woodblock | - | - | - |
| med_enm | 0.165 | 0.093 | 0.000 |
| med_greek | 0.027 | 0.000 | 0.000 |
| med_hebrew | 0.000 | 0.000 | 0.000 |
| med_latin | 0.183 | 0.048 | 0.000 |
| ru_print | 0.899 | 0.884 | 0.228 |
| table_es | 0.998 | 0.865 | 0.941 |
| table_zh | 0.849 | 0.517 | 0.126 |
| ur_print | 0.316 | 0.005 | 0.000 |
| visual | 0.000 | 0.120 | 0.000 |
| zh_toc | 0.731 | 0.235 | 0.000 |
| ALL | 0.612 | 0.474 | 0.342 |

Notes:
* **Repetition loops (MinerU on MLX).** The mlx client ignores MinerU's `no_repeat_ngram_size`. Before the fix, ru_print pages produced about 17k characters at about 200 s/page (CER 3.4). With `repetition_penalty=1.05`, a cap of 2048 tokens per block, and collapse of repeated units, ru_print CER dropped to 0.069 and time to 43 s/page. Override with `MINERU_REPETITION_PENALTY` / `MINERU_MAX_BLOCK_TOKENS`.
* **Reading order.** MinerU's layout ordering was correct on prints, pamphlets and tables (bow_f1 is about 1 minus CER). docling-standard ordering is fine on simple pages. granite-docling loops and hallucinates on dense or non-Latin pages (CER above 1, about 100 s/page).
* **Bboxes.** mineru-vlm and docling-standard returned a bbox on every block. granite-docling returned one on 98% of blocks (DocTags locations); the rest are `null`.
* **Japanese.** Apple Vision OCR and granite-docling returned nothing usable on vertical woodblock text.
