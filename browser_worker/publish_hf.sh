#!/usr/bin/env bash
# Publish our browser model builds to the Hugging Face Hub.
#
#   browser_worker/publish_hf.sh                 # all four, to ocr-runner/<name>
#   HF_ORG=my-org browser_worker/publish_hf.sh Nemotron-3.5-Parse-ONNX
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
ORG="${HF_ORG:-ocr-runner}"
HF="$(command -v hf || echo "$HOME/.local/bin/hf")"
BUILDS=("$@")
[ ${#BUILDS[@]} -eq 0 ] && BUILDS=(LightOnOCR-3-1B-ONNX LightOnOCR-3-4B-ONNX chandra-ocr-2-ONNX Nemotron-3.5-Parse-ONNX)

for name in "${BUILDS[@]}"; do
  src="$HERE/models/ocr-runner/$name"
  card="$HERE/model_cards/$name.md"
  [ -d "$src" ] || { echo "no build at $src" >&2; exit 1; }
  [ -f "$card" ] || { echo "no model card at $card" >&2; exit 1; }

  # stage with hard links (same disk, no copies), under the gitignored models/
  stage="$HERE/models/.publish/$name"
  rm -rf "$stage" && mkdir -p "$stage/onnx"
  for f in "$src"/*.json "$src"/*.jinja "$src"/LICENSE* "$src"/*NOTICE* "$src"/*ATTRIBUTION*; do
    [ -f "$f" ] && ln "$f" "$stage/"
  done
  for f in "$src"/onnx/*_q4.onnx* "$src"/onnx/vision_encoder_q8.onnx*; do
    [ -f "$f" ] && ln "$f" "$stage/onnx/"
  done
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
