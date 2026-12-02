#!/usr/bin/env bash
# Start the NDL Kotenseki OCR-Lite service on $PORT (default 8770) using the project-local venv.
set -euo pipefail
cd "$(dirname "$0")"
export UV_PROJECT_ENVIRONMENT="$PWD/.venv"
exec uv run --frozen uvicorn app:app --host "${HOST:-127.0.0.1}" --port "${PORT:-8770}" "$@"
