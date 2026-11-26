#!/usr/bin/env bash
# Start the layout service on $PORT (default 8765) using the project-local venv.
set -euo pipefail
cd "$(dirname "$0")"
export UV_PROJECT_ENVIRONMENT="$PWD/.venv"
exec uv run --frozen uvicorn app:app --host "${HOST:-127.0.0.1}" --port "${PORT:-8765}" "$@"
