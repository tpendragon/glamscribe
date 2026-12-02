# native/

Model servers for running OCR models natively (not in a browser): for the
evals (`docs/EVALS.md`) and for command-line volunteers
(`mix ocr.volunteer`). The coordinator never runs any of these.

| path | what | port | used by |
|---|---|---|---|
| `run_evals.sh` | start each model's server, run its eval, stop it | | `docs/EVALS.md` |
| `llama/` | llama.cpp `llama-server` presets for every GGUF model (`models.ini`), the sha256-pinned weights manifest (`weights.json`, also the page models), and `serve` to start it | 8090 | evals, command-line volunteers (`OCR_RUNTIME=gguf`) |
| `gguf/` | GGUF weights, from `mix ocr.fetch_models` (git-ignored) | | `llama/` |
| `vlm_server/` | mlx-vlm on Apple Silicon: Nemotron Parse, OvisOCR3, the Cairo Genizah Hebrew model and others | 8080–8087 | evals |
| `classic_server/` | Tesseract, PP-OCRv6, RapidOCR, Apple Vision behind one API | 8771 | evals (`tesseract`) |
| `htr_server/` | Kraken HTR (medieval manuscripts) | 8774 | evals (`kraken`) |
| `kotenocr_server/` | NDL Kotenseki OCR-Lite (Japanese woodblock) | 8770 | evals (`kotenocr`) |
| `docpipe_server/` | MinerU and Docling page parsers | 8772–8773 | evals (`mineru`) |

Each Python server has its own `uv` project and venv (`uv` comes from
devbox): `devbox run -- native/<server>/run.sh` creates the venv on first
run. Each server's README covers its models, settings and measurements. The
prompts the app sends are in `priv/prompts/`. Which pipeline talks to which
server, and at what URL (env overridable), is in `lib/glam_scribe/models.ex`.
