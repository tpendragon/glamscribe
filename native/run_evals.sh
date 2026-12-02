#!/usr/bin/env bash
# Run the native evals: for each pipeline, start the model server it needs,
# run `mix ocr.eval` over the eval set, stop the server. One model in memory
# at a time. See docs/EVALS.md.
#
#   native/run_evals.sh                    # every native pipeline the routing table weighs
#   native/run_evals.sh tesseract ovis     # some of them
#   NOTES="why" native/run_evals.sh ...    # a note on each run
#   EVAL_ONLY=en_print native/run_evals.sh tesseract   # some categories (a quick check)
#
# Needs: Postgres up (`lando start`) and `mix setup` done, `uv` on PATH
# (devbox), the page models (`mix ocr.fetch_models page-models`), and per
# pipeline what `need` below names. Logs: tmp/evals/<pipeline>.log
set -uo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
LOGS=$ROOT/tmp/evals
mkdir -p "$LOGS"

ALL=(tesseract nemotron-page ovis lighton4b-gguf-q8 chandra-page-gguf-q8 'qwen35-4b-gguf>chandra-gguf' genizah-v21b)
VLM=$ROOT/native/vlm_server/models
GENIZAH=$VLM/qwen3-vl-8b-hebrew-v21b-step1200-mlx-8bit

log() { echo "[$(date '+%F %T')] $*"; }

wait_up() { # url
  for _ in $(seq 1 300); do curl -sf -o /dev/null "$1" && return 0; sleep 2; done
  log "server at $1 never came up"; return 1
}

SPID=""
start() { # url cmd...
  local url=$1; shift
  "$@" > "$LOGS/server.log" 2>&1 &
  SPID=$!
  wait_up "$url"
}
stop() {
  [ -n "$SPID" ] || return 0
  pkill -TERM -P "$SPID" 2>/dev/null; kill -TERM "$SPID" 2>/dev/null
  for _ in $(seq 1 30); do kill -0 "$SPID" 2>/dev/null || break; sleep 1; done
  kill -KILL "$SPID" 2>/dev/null; SPID=""
}
trap stop EXIT

need() { # file-or-dir hint
  [ -e "$1" ] && return 0
  log "missing $1: $2"; return 1
}

mlx() { PORT=$1 start "http://127.0.0.1:$1/v1/models" native/vlm_server/run.sh "$2"; }
llama() {
  for g in "$@"; do mix ocr.fetch_models "$g" || return 1; done
  start http://127.0.0.1:8090/health env MODELS_MAX=2 native/llama/serve
}

# the server for a pipeline, and which eval pages it reads
setup() {
  ONLY=()
  case "$1" in
    tesseract) command -v tesseract >/dev/null || { log "tesseract not on PATH (run under devbox: devbox run -- native/run_evals.sh)"; return 1; }
      start http://127.0.0.1:8771/docs native/classic_server/run.sh ;;
    nemotron-page) mlx 8083 geoHeil/Nemotron-3.5-Parse-MLX-bf16 ;;
    ovis) need "$VLM/OvisOCR3-mlx-bf16" "convert it (native/vlm_server/README.md, OvisOCR3)" && mlx 8084 "$VLM/OvisOCR3-mlx-bf16" ;;
    lighton4b-gguf-q8) llama lightonocr3-4b-q8 ;;
    chandra-page-gguf-q8) llama chandra2-q8 ;;
    'qwen35-4b-gguf>chandra-gguf') llama qwen35-4b-q8 chandra2-q8 ;;
    # a Hebrew model: only the Hebrew pages
    genizah-v21b) ONLY=(--only med_hebrew,geniza,he_)
      need "$GENIZAH" "merge and convert it (native/vlm_server/README.md, Cairo Genizah)" && mlx 8085 "$GENIZAH" ;;
    *) log "no server recipe for $1 (start its server yourself and run: mix ocr.eval '$1')"; return 1 ;;
  esac
  [ -z "${EVAL_ONLY:-}" ] || ONLY=(--only "$EVAL_ONLY")
}

[ $# -gt 0 ] && PIPELINES=("$@") || PIPELINES=("${ALL[@]}")
failed=()
for p in "${PIPELINES[@]}"; do
  log "START $p"
  if setup "$p"; then
    mix ocr.eval "$p" ${ONLY[@]+"${ONLY[@]}"} --notes "${NOTES:-native/run_evals.sh}" > "$LOGS/$p.log" 2>&1
    rc=$?
    log "END $p exit=$rc  $(grep -E '^run [0-9]+' "$LOGS/$p.log" | tail -1)"
    [ $rc -eq 0 ] || failed+=("$p")
  else
    failed+=("$p")
  fi
  stop
done

[ ${#failed[@]} -eq 0 ] && log "all done" || { log "failed: ${failed[*]} (logs in $LOGS)"; exit 1; }
