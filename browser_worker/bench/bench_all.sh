#!/usr/bin/env bash
# Run a browser model over every eval page (with ground truth), a few pages
# per fresh browser: the browser's memory grows page by page, so a long run
# in one browser hits the MAX_RSS_MB guard. Result files:
# browser_worker/results/ocr_<model>_<device>_<dtype>_<side>_<TAG>_<n>.json
#
#   browser_worker/bench/bench_all.sh <model> <dtype> <maxSide> <tag> [pages per browser] [category prefixes]
#   browser_worker/bench/bench_all.sh tpendragon/kraken-ppocrv6-medium-ONNX fp32 2000 all 25
#   MAX_NEW=8192 browser_worker/bench/bench_all.sh tpendragon/LightOnOCR-3-1B-ONNX q4 1540 tok8k 10 en_,es_
#   PROMPT=grounding browser_worker/bench/bench_all.sh tpendragon/LightOnOCR-3-1B-ONNX q4 1540 grounding 10
#
# Needs the bench server (node browser_worker/bench/serve.mjs 8777) and the
# eval images (mix ocr.evals.fetch_images). Other bench_ocr.mjs env vars pass
# through (REGIONS, CROP_MAX, MAX_PIXELS, PROMPT, DEVICE=wasm, PORT, ...).
set -uo pipefail
[ $# -ge 4 ] || { sed -n 2,14p "$0"; exit 2; }
model=$1 dtype=$2 side=$3 tag=$4 chunk=${5:-10} only=${6:-}
cd "$(dirname "$0")/../.."
port=${PORT:-8777}
curl -sf -o /dev/null "http://127.0.0.1:$port/browser_worker/bench/bench_ocr.html" ||
  { echo "start the bench server first: node browser_worker/bench/serve.mjs $port &" >&2; exit 1; }

ids=$(ONLY="$only" node -e '
  const fs = require("fs"), only = process.env.ONLY.split(",").filter(Boolean);
  const pages = fs.readdirSync("evals").filter((f) => /^pages.*\.json$/.test(f))
    .flatMap((f) => JSON.parse(fs.readFileSync("evals/" + f)));
  const ids = pages.filter((p) => fs.existsSync(`evals/ground_truth/${p.id}.md`))
    .filter((p) => !only.length || only.some((c) => p.category.startsWith(c)))
    .map((p) => p.id).sort();
  console.log(ids.join("\n"));')

missing=$(for id in $ids; do [ -f "evals/images/$id.jpg" ] || echo "$id"; done)
[ -z "$missing" ] || { echo "missing eval images (mix ocr.evals.fetch_images): $(echo $missing | head -c 200)" >&2; exit 1; }

n=0
echo "$ids" | xargs -n "$chunk" | while read -r batch; do
  n=$((n + 1))
  echo "== $tag $n: $(echo $batch | wc -w | tr -d ' ') pages"
  MAX_RSS_MB=${MAX_RSS_MB:-20000} TAG="${tag}_$n" \
    node browser_worker/bench/bench_ocr.mjs "$port" "${DEVICE:-webgpu}" "$dtype" "$side" "${batch// /,}" "$model"
done
