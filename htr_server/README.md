# htr_server — Kraken HTR for medieval manuscripts

This is an OpenAI-chat-compatible HTTP wrapper around [Kraken](https://kraken.re) 7.1.1. It runs in two stages:

1. BLLA baseline layout analysis finds the text lines.
2. A per-model CTC line recognizer transcribes them.

It is aimed at medieval Latin and Romance bookhands using CATMuS-Medieval, plus Hebrew and Greek.
Research notes, measured CERs and a fine-tuning plan are in [RESEARCH.md](RESEARCH.md).

## Setup

```bash
cd /Users/tpendragon/Projects/ocr_runner/htr_server
export UV_PROJECT_ENVIRONMENT=/Users/tpendragon/Projects/ocr_runner/htr_server/.venv
uv sync --frozen --managed-python --python 3.12     # kraken 7.1.1 + torch 2.14 (~1.5 GB)
./fetch_models.sh            # all models (~230 MB) into ./models, md5-checked
./fetch_models.sh core       # or only: segmenter + CATMuS 1.6.2 + Hebrew + Greek (~60 MB)
./run.sh                     # http://127.0.0.1:8774  (HOST / PORT env override)
```

`fetch_models.sh` downloads straight from Zenodo (`https://zenodo.org/records/<id>/files/<file>`).
The alternative is `.venv/bin/kraken get 10.5281/zenodo.<id>`, but that stores files under
`~/Library/Application Support/htrmopo/<uuid>/`, and you would then copy or rename them into `./models`.

## API

`POST /v1/chat/completions`

Send OpenAI chat format with one base64 `image_url` content part. Any text prompt is ignored. The image can be a full page or a cropped region.

```json
{"model": "kraken:catmus-medieval",
 "messages": [{"role": "user", "content": [{"type": "image_url", "image_url": {"url": "data:image/jpeg;base64,..."}}]}]}
```

The response looks like this:

```json
{"choices": [{"message": {"role": "assistant", "content": "line 1\nline 2..."}, "finish_reason": "stop"}],
 "usage": {"completion_tokens": 812},
 "lines": [{"baseline": [[x,y],...], "boundary": [[x,y],...], "text": "...", "conf": 0.93}],
 "timings": {"segmentation_s": 6.9, "recognition_s": 1.2, "total_s": 8.1}}
```

- `content` is the non-empty recognised lines in BLLA reading order, joined by `"\n"`.
- `usage.completion_tokens` is the number of characters, since CTC models have no tokens.
- If BLLA finds no line, which is typical for a tight crop of a single line, the whole image is recognised as one line.
- Small images (shorter side ≤ 600 px) get 32 px of padding before segmentation.

Other endpoints:
- `GET /health` reports the device, which models are loaded and which files are present.
- `GET /v1/models` lists the model ids.

### Model ids

The format is `kraken:<name>[+genizahseg][:seg=general|bundled|genizah][:dir=lr|rl][:views=1]`.

| id | model (Zenodo record) | output convention |
|---|---|---|
| `kraken:catmus-medieval` (default; aliases `catmus`, `latin`, `medieval`) | CATMuS Medieval 1.6.2 (21488839), Latin and Romance bookhands, 8th–16th c. | **graphemic**: abbreviations kept (ꝑ ⁊ q̃ dn̄e), NFD |
| `kraken:catmus-medieval-1.5` | CATMuS Medieval 1.5.0 (12743230) | graphemic |
| `kraken:tridis` | TRIDIS (10788591), documentary Latin, Old French and Spanish, 11th–16th c. | semi-diplomatic, **abbreviations expanded** (about 3x slower) |
| `kraken:latin-expanded` | Burchards Dekret (13736584), 11th-c. Caroline Latin | expanded/normalised |
| `kraken:hebrew` (aliases `he`, `biblia`) | BiblIA_01 (5468286), medieval Hebrew bookhands | Hebrew; segmentation runs right-to-left |
| `kraken:hebrew+genizahseg` | Cairo Genizah segmenter (HF `isaacmg/kraken-genizah-segmenter`, `ktivseg_e10`) + BiblIA_01 | same as `kraken:hebrew`; see "Cairo Genizah segmenter" below |
| `kraken:greek` (aliases `el`, `grc`) | greek_minuscule_s9-12_NFC (15838142), BBAW preview | polytonic, NFC |
| `kraken:greek-meleagre` | Pal. gr. 23 fine-tune (10932751) | polytonic, NFD |
| `kraken:greek-print` | CLLG polytonic Greek (23999544) | **printed** critical editions only |
| `kraken:ppocrv6-medium` | Kraken 7.1 PP-OCRv6 multilingual base (21788410) | mixed conventions; meant as a fine-tuning base |

Model options:
- `seg=general` (default) uses the 2026 BLLA general model (22879549), which is kraken 7.2's new default.
- `seg=bundled` uses the older BLLA that ships with kraken 7.1.1.
- `seg=genizah` uses the Cairo Genizah segmenter with any recognizer; `+genizahseg` is shorthand for it.
- `views=1` turns on multi-view segmentation (see below). It costs 1.5–3× the segmentation time.
- `dir=` overrides the principal text direction used for reading order.

Licences:
- CATMuS, Meleagre, CLLG, Burchard: CC-BY-4.0
- BiblIA, greek_minuscule: CC-BY-SA-4.0
- TRIDIS: MIT
- BLLA, PP-OCRv6, Genizah segmenter: Apache-2.0

### Environment variables

- `KRAKEN_DEVICE`: `cpu` (default) or `mps`.
- `KRAKEN_THREADS`: default 8.
- `KRAKEN_BATCH`: default 16.
- `HTR_MAX_SIDE`: images are downscaled above this size, default 3500.
- `HTR_MODEL_DIR`: default `./models`.
- `HTR_SEG`: default `general`.

Requests are serialised by a lock. A 2000-px page takes about 12–15 s on M1 Ultra CPU, most of it in BLLA.

## Cairo Genizah segmenter (`kraken:hebrew+genizahseg`)

`models/genizah-ktivseg-e10.safetensors` is `ktivseg_e10.safetensors` from
[isaacmg/kraken-genizah-segmenter](https://huggingface.co/isaacmg/kraken-genizah-segmenter), pinned to revision `0f58d3f`
(sha256 `c4d29e84…6546488`, fetched by `./fetch_models.sh`). It is the kraken 7 BLLA 2026 base model (Zenodo 22879549),
fine-tuned on 2,000 KTIV (National Library of Israel) Genizah pages of Hebrew, Aramaic and Judaeo-Arabic literary manuscripts.
It is Apache-2.0 and comes from the Oct 2026 Cairo Genizah AI project (code: github.com/AIStream-Peelout/historical-document-analysis).
It is a segmentation model only. The authors pair it with the MiDRASH `Gen_01` recognizer, which we do not have, so here it
feeds BiblIA_01. Segment the RGB page, not a binarised one; `_prepare` already converts to RGB. The card reports Gen_01
religious-page CER 0.587 → 0.409 against BLLA 2026 on binarised input, and 0.336 with multi-view.

`views=1` follows the card's `views.py` and the `KRAKEN_MULTISCALE` mode of the authors' k7 service. BLLA resizes every page to an 1800 px
height, so large script reaches it far bigger than it was trained on. A view resizes the page to that height and pads the
bottom to `height / scale`. Scales 1.0 and 0.5 are segmented, and 0.33 too if 0.5 wins. Recognition always runs on the
full-resolution page, and the view with the highest Σ(letters × mean confidence) is kept. `timings.view_scale` reports
which view won. Rotated views (90°/270°) are not implemented.

**Measured 2026-11-25.** CER is whitespace-normalised Levenshtein / GT length. Crops are IIIF regions at `!1600,1600`; the
med_hebrew crop holds the whole text block. The print crops are scored against the best-matching GT substring.

| page | `hebrew` (bundled seg) | `hebrew:seg=general` | `hebrew+genizahseg` | `+genizahseg:views=1` |
|---|---|---|---|---|
| med_hebrew (page / crop) | 0.319 / 0.829 | 0.370 / 0.361 | **0.302** / 0.333 | **0.302 / 0.277** |
| he_print letterpress (page / crop) | **0.129** / 0.193 | 0.150 / 0.134 | 0.150 / **0.130** | 0.150 / 0.130 |
| he_print typewriter (page / crop) | 0.335 / 0.288 | 0.331 / 0.291 | **0.317 / 0.277** | 0.317 / 0.277 |
| geniza ENA 2804.10 c1 (literary autograph) | 0.875 | 0.455 | **0.381** | 0.381 |
| geniza ENA 2804.10 c2 (stored upside down) | 0.872 | 0.787 | 0.767 | 0.767 |
| geniza ENA NS 18.33 (Halevi letter, Judaeo-Arabic) | 0.727 | 0.718 | 0.727 | 0.727 |
| geniza ENA NS 38.12 (legal deed; GT mostly `[?]`) | 0.97 | 0.99 | 1.01 | 1.01 |

- The Genizah segmenter is the best or equal-best segmenter on every page. Its clearest wins are the Genizah literary page
  (0.875 → 0.381) and crops, where it no longer fragments lines the way the bundled BLLA does (0.829 → 0.333).
- On Genizah documentary hands the **recognizer** is the bottleneck. BiblIA is a bookhand model, so CER stays around 0.7.
- Multi-view changed only the med_hebrew crop (0.333 → 0.277); everywhere else scale 1.0 won.
- Speed is 10–25 s per page, the same as the other segmenters. `views=1` adds about 5–10 s.

## Evaluation

Start the server, then run:

```bash
.venv/bin/python -I eval_cer.py kraken:catmus-medieval kraken:tridis
EVAL_GLOB='med_hebrew*.jpg' .venv/bin/python -I eval_cer.py kraken:hebrew
```

This scores CER against both `evals/ground_truth/<id>.md` (expanded) and `<id>.diplomatic.md`. Both a strict and a "loose" score are reported; the loose score folds case, u/v, i/j, ſ, punctuation and macron/tilde. Rows are written to `results_<model>.jsonl`.

## Notes

- Use a graphemic model (CATMuS) for diplomatic output and an expanded model (TRIDIS) for reading text. You can also post-expand CATMuS output; see RESEARCH.md §5.
- Decorated or painted initials are usually not recognised: the first letter of a verse is often missing.
- `Dockerfile` is provided but has not been built. It does not bake in models by default; use `--build-arg FETCH_MODELS=core|all` or mount `./models`.
