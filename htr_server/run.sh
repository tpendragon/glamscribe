#!/usr/bin/env bash
# Start the Kraken HTR service on $PORT (default 8774) using the project-local venv.
# First run: ./fetch_models.sh   (downloads ~150 MB of Kraken models into ./models)
set -euo pipefail
cd "$(dirname "$0")"
export UV_PROJECT_ENVIRONMENT=/Users/tpendragon/Projects/ocr_runner/htr_server/.venv
UV="${UV:-$(command -v uv || echo /nix/store/ipknqjd32qvnp3jj1yn85kqw2sfdqyfa-uv-0.13.9/bin/uv)}"
exec "$UV" run --frozen --managed-python --python 3.12 uvicorn app:app --host "${HOST:-127.0.0.1}" --port "${PORT:-8774}" "$@"
