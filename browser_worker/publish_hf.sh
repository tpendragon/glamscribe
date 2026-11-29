#!/usr/bin/env bash
# Publish our browser model builds to the Hugging Face Hub.
#
#   browser_worker/publish_hf.sh                 # all four, to tpendragon/<name>
#   HF_ORG=my-org browser_worker/publish_hf.sh Nemotron-3.5-Parse-ONNX
#   browser_worker/publish_hf.sh ocr-runner-page-models   # router, script and layout models
#   PRIVATE=1 browser_worker/publish_hf.sh ...   # new repos start private
#   DRY_RUN=1 browser_worker/publish_hf.sh ...   # stage and list, upload nothing
#
# Log in first (`hf auth login`); this script never reads or takes a token.
# Each build uploads only what browsers load: configs, tokenizer, chat
# template, the q4 graphs (plus Nemotron's q8 vision encoder), licence files
# and a model card from browser_worker/model_cards/<name>.md as README.md.
# The unquantized export graphs stay local. Re-running resumes or updates.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ORG="${HF_ORG:-tpendragon}"
HF="$(command -v hf || echo "$HOME/.local/bin/hf")"
BUILDS=("$@")
[ ${#BUILDS[@]} -eq 0 ] && BUILDS=(LightOnOCR-3-1B-ONNX LightOnOCR-3-4B-ONNX chandra-ocr-2-ONNX Nemotron-3.5-Parse-ONNX)

ROOT="$(cd "$HERE/.." && pwd)"
# ocr-runner-page-models: the router, script/orientation and layout models
# the coordinator serves to workers (`mix ocr.fetch_models page-models`)
PAGE_MODELS=(router/model/labels.json router/model/router_uint8.onnx
  router/model/script_labels.json router/model/script_crops.onnx
  model_server/models/pp_doclayout_v3.onnx model_server/models/pp_doclayout_v3_fp16.onnx
  browser_worker/model_cards/ocr-runner-page-models/example.py)

for name in "${BUILDS[@]}"; do
  card="$HERE/model_cards/$name.md"
  [ -f "$card" ] || { echo "no model card at $card" >&2; exit 1; }
  # stage with hard links (same disk, no copies), under the gitignored models/
  stage="$HERE/models/.publish/$name"
  rm -rf "$stage" && mkdir -p "$stage/onnx"

  if [ "$name" = ocr-runner-page-models ]; then
    rmdir "$stage/onnx"
    for f in "${PAGE_MODELS[@]}"; do
      [ -f "$ROOT/$f" ] || { echo "missing $f" >&2; exit 1; }
      ln "$ROOT/$f" "$stage/"
    done
  else
    src="$HERE/models/tpendragon/$name"
    [ -d "$src" ] || { echo "no build at $src" >&2; exit 1; }
    for f in "$src"/*.json "$src"/*.jinja "$src"/LICENSE* "$src"/*NOTICE* "$src"/*ATTRIBUTION*; do
      [ -f "$f" ] && ln "$f" "$stage/"
    done
    for f in "$src"/onnx/*_q4.onnx* "$src"/onnx/vision_encoder_q8.onnx*; do
      [ -f "$f" ] && ln "$f" "$stage/onnx/"
    done
  fi
  cp "$card" "$stage/README.md"

  # Chandra's licence must travel with any copy of the model
  if [ "$name" = chandra-ocr-2-ONNX ] && [ ! -f "$stage/LICENSE" ]; then
    curl -sfL https://huggingface.co/datalab-to/chandra-ocr-2/resolve/main/LICENSE -o "$stage/LICENSE"
  fi

  echo "== $ORG/$name ($(du -shL "$stage" | cut -f1))"
  (cd "$stage" && find . -type f | sort | sed 's/^/   /')
  [ -n "${DRY_RUN:-}" ] && continue

  "$HF" upload "$ORG/$name" "$stage" . \
    --commit-message "Upload $name (q4 ONNX for the browser)" \
    $([ -n "${PRIVATE:-}" ] && echo --private)
done
