#!/usr/bin/env bash
# Start the docpipe servers (foreground). Usage:
#   ./run.sh mineru    # MinerU2.5-Pro VLM (mlx)          -> 127.0.0.1:8772
#   ./run.sh docling   # Docling standard + granite (mlx) -> 127.0.0.1:8773
#   ./run.sh both      # both in background, logs in ./logs, Ctrl-C stops both
# Env: HOST, PORT (single-engine only), DOCPIPE_PRELOAD=0 to skip model preload.
set -euo pipefail
ROOT=/Users/tpendragon/Projects/ocr_runner/docpipe_server
UV=${UV:-/nix/store/ipknqjd32qvnp3jj1yn85kqw2sfdqyfa-uv-0.13.9/bin/uv}

start() {
  local engine=$1
  cd "$ROOT/$engine"
  LOGURU_LEVEL=${LOGURU_LEVEL:-INFO} DOCPIPE_ENGINE=$engine UV_PROJECT_ENVIRONMENT="$ROOT/$engine/.venv" \
    exec "$UV" run --frozen --managed-python --python 3.12 python "$ROOT/app.py"
}

case "${1:-both}" in
  mineru|docling) start "$1" ;;
  both)
    mkdir -p "$ROOT/logs"
    ( unset PORT; start mineru ) >"$ROOT/logs/mineru.log" 2>&1 &
    P1=$!
    ( unset PORT; start docling ) >"$ROOT/logs/docling.log" 2>&1 &
    P2=$!
    trap 'kill $P1 $P2 2>/dev/null' INT TERM EXIT
    echo "mineru pid $P1 (:8772), docling pid $P2 (:8773); logs in $ROOT/logs"
    wait
    ;;
  *) echo "usage: $0 [mineru|docling|both]" >&2; exit 2 ;;
esac
