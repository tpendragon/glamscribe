#!/usr/bin/env bash
# uv wrapper pinned to the project-local venv (devbox otherwise exports
# UV_PROJECT_ENVIRONMENT=<repo>/.venv, a venv shared with the rest of the repo).
set -euo pipefail
cd "$(dirname "$0")"
export UV_PROJECT_ENVIRONMENT="$PWD/.venv"
exec uv "$@"
