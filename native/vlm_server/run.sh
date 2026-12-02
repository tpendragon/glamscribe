#!/usr/bin/env bash
# Start mlx_vlm.server on 127.0.0.1:8080 (override with HOST/PORT), preloading a model.
# Usage: devbox run -- native/vlm_server/run.sh [model-id]
set -euo pipefail
MODEL="${1:-${MODEL:-jefflaporte/chandra-ocr-2-MLX-8bit}}"
exec "$(dirname "$0")/uv.sh" run --frozen mlx_vlm.server \
  --host "${HOST:-127.0.0.1}" --port "${PORT:-8080}" --model "$MODEL"
