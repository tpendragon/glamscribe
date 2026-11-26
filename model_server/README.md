# model_server — layout service

Small FastAPI service that runs **PP-DocLayoutV3** (PaddlePaddle, Apache-2.0) and returns
layout regions in **predicted reading order**. It is the layout stage for the
ocr_runner pipeline (the Elixir app calls it over HTTP).

The model runs through the HuggingFace **transformers** port
(`PaddlePaddle/PP-DocLayoutV3_safetensors`, `PPDocLayoutV3ForObjectDetection`) with plain
PyTorch, so there's no PaddlePaddle dependency. It uses MPS on Apple Silicon, CUDA when
it's available, and CPU otherwise. The weights are about 130 MB and live in the default
HF cache.

## Run (dev, macOS)

```sh
cd /Users/tpendragon/Projects/ocr_runner
devbox run -- model_server/uv.sh sync      # first time
devbox run -- model_server/run.sh          # serves on http://127.0.0.1:8765
```

`run.sh` / `uv.sh` pin uv to `model_server/.venv`. devbox exports
`UV_PROJECT_ENVIRONMENT=<repo>/.venv`, which is shared with the rest of the repo, so a
plain `uv run --project model_server` would install torch there. If you'd rather call uv
directly:
`devbox run -- env UV_PROJECT_ENVIRONMENT=$PWD/model_server/.venv uv run --project model_server --directory model_server uvicorn app:app --port 8765`.

Environment variables: `PORT` (8765), `HOST` (127.0.0.1 in run.sh), `LAYOUT_DEVICE`
(`auto`|`mps`|`cpu`|`cuda`), `LAYOUT_THRESHOLD` (0.3), `LAYOUT_MODEL` (HF repo id),
`LAYOUT_MAX_BYTES`, `LAYOUT_FETCH_TIMEOUT`.

## API

`GET /health` → `{"status":"ok","model":"PP-DocLayoutV3","device":"mps",...}`. It returns
503 until the model has loaded.

`POST /layout` accepts any of these:
- multipart: `curl -F image=@page.jpg localhost:8765/layout`
- JSON URL: `curl -H 'content-type: application/json' -d '{"url":"https://..."}' localhost:8765/layout`
- JSON base64: `{"image_base64": "..."}`
- raw body with `Content-Type: image/jpeg|png|...`

Query params:

| param | default | meaning |
|---|---|---|
| `order` | `model` | `model` = PP-DocLayoutV3's own reading-order head; `xycut` = geometric recursive XY-cut |
| `direction` | `auto` | only used by `xycut`: `ltr`, `rtl` (Arabic/Hebrew), `vertical_rtl` (vertical CJK), `auto` (picks `vertical_rtl` if `vertical_text` dominates, otherwise `ltr`; it can't detect RTL scripts) |
| `threshold` | `0.3` | minimum detection score |
| `polygons` | `false` | include the model's polygon outline per region (useful for warped pages) |

Response:

```json
{"width":1502,"height":2000,"model":"PP-DocLayoutV3","device":"mps","order_source":"model",
 "elapsed_ms":171.6,
 "regions":[{"bbox":[149,98,628,140],"label":"header","raw_label":"header","score":0.71,"order":0}, ...]}
```

`bbox` is `[x1,y1,x2,y2]` in pixels of the submitted image, after EXIF rotation. Regions
are sorted by reading order, so `order` is the same as the array index. `elapsed_ms` covers
preprocessing, the forward pass and post-processing, but not upload or decode.

### Labels

`label` is the normalised label. `raw_label` is the model's native label (25 classes).

| label | raw_label(s) |
|---|---|
| text | text, abstract |
| vertical_text | vertical_text |
| title | doc_title |
| heading | paragraph_title |
| caption | figure_title |
| image | image |
| chart | chart |
| table | table |
| formula | display_formula, inline_formula |
| formula_number | formula_number |
| header / footer | header, header_image / footer, footer_image |
| page_number | number |
| footnote | footnote, vision_footnote |
| aside_text | aside_text (marginalia) |
| reference | reference, reference_content |
| toc | content |
| seal | seal |
| algorithm | algorithm |

## Post-processing notes

- The HF post-processor takes the top-k over (query × class) and has no NMS. `layout.dedupe`
  therefore does greedy NMS: it drops cross-label duplicates with IoU > 0.7, drops a box of
  the same raw label that mostly contains (or sits inside) a higher-scoring box (these are
  alternative groupings that show up at low thresholds), and drops low-confidence boxes
  that cover the whole page. The model's reading order is kept for the boxes that survive.
- `xycut` puts headers first. It then orders the body by recursive XY-cut, cutting along
  the widest whitespace gap with columns ordered by `direction`. Marginalia, footnotes,
  footers and page numbers go last.

## Visualise

With the server running:

```sh
devbox run -- model_server/uv.sh run --frozen python scripts/visualize.py OUT_DIR $PWD/evals/images/*.jpg [--order xycut --direction rtl]
```

## Container

```sh
docker build -t ocr-layout model_server/      # bakes weights in by default (BAKE_WEIGHTS=1)
docker run -p 8765:8765 ocr-layout
```

On Linux, the lockfile pulls CPU-only torch wheels from download.pytorch.org (see
`[tool.uv.sources]`). For a GPU deployment, point that index at a CUDA build (e.g. `cu128`).
On Cloud Run, CPU inference takes about 1–3 s per page, so give it 2–4 vCPUs and 2 GiB.
