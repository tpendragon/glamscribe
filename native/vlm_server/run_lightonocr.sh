#!/usr/bin/env bash
# LightOnOCR-3 on 127.0.0.1:8082 (override with HOST/PORT).
# Usage: devbox run -- native/vlm_server/run_lightonocr.sh [4B|0.8B]     (default 4B)
# mlx-community publishes no trustworthy 8-bit build of LightOnOCR-3, so on first run this
# converts the official bf16 weights (lightonai/LightOnOCR-3-<size>) to MLX 8-bit under
# native/vlm_server/models/ (git-ignored). The vision tower stays bf16. LM_BITS=bf16 serves the raw
# HF repo instead (no conversion; about 1.5x slower decode for the 4B).
set -euo pipefail
cd "$(dirname "$0")"
SIZE="${1:-4B}"
REPO="lightonai/LightOnOCR-3-${SIZE}"
if [[ "${LM_BITS:-8}" == "bf16" ]]; then
  MODEL="$REPO"
else
  MODEL="$PWD/models/LightOnOCR-3-${SIZE}-mlx-8bit"
  if [[ ! -f "$MODEL/config.json" ]]; then
    ./uv.sh run --frozen mlx_vlm.convert --hf-path "$REPO" -q --q-bits 8 --q-group-size 64 --mlx-path "$MODEL"
  fi
fi
HOST="${HOST:-127.0.0.1}" PORT="${PORT:-8082}" exec ./run.sh "$MODEL"
