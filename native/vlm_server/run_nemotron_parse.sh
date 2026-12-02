#!/usr/bin/env bash
# NVIDIA Nemotron 3.5 Parse (MLX bf16 conversion, native mlx-vlm `nemotron_parse_v3_5`) on
# 127.0.0.1:8083 (override with HOST/PORT). The model is 0.63B; bf16 is only 1.3 GB, so there
# is no reason to use the 8-bit build (geoHeil/Nemotron-3.5-Parse-MLX-8bit), which shifts boxes.
# Usage: devbox run -- native/vlm_server/run_nemotron_parse.sh
set -euo pipefail
cd "$(dirname "$0")"
HOST="${HOST:-127.0.0.1}" PORT="${PORT:-8083}" exec ./run.sh "${MODEL:-geoHeil/Nemotron-3.5-Parse-MLX-bf16}"
