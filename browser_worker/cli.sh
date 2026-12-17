#!/bin/sh
# GlamScribe: read pages with the browser models from a terminal, no tab to
# keep open. /contribute shows the line to paste, with your models and token:
#
#   curl -fsSL https://glamscribe.com/volunteer/cli.sh | sh -s -- --token <token> --models lighton-1b
#
# Everything lives in ~/glamscribe-volunteer (GLAMSCRIBE_DIR): the volunteer
# script (cli.mjs, fetched fresh each run), Playwright and its Chromium, the
# models it downloads and, only when this machine has no Node.js 18+, a copy
# of Node from nodejs.org (checksum verified). Nothing is installed anywhere
# else; delete the folder to remove it all. Arguments go to cli.mjs (--help).
set -eu

DIR="${GLAMSCRIBE_DIR:-$HOME/glamscribe-volunteer}"
SERVER="https://glamscribe.com"
# the Playwright the volunteer script is tested with (browser_worker/package.json;
# Renovate updates both together)
# renovate: datasource=npm depName=playwright
PLAYWRIGHT="1.65.2"
# Node's current LTS line, from nodejs.org
NODE_DIST="${GLAMSCRIBE_NODE_DIST:-https://nodejs.org/dist/latest-v24.x}"

say() { printf 'glamscribe: %s\n' "$*" >&2; }
fail() { say "$*"; exit 1; }

# the server to fetch the script from is the one it will read for
prev=""
for a in "$@"; do
  case "$a" in --server=*) SERVER="${a#--server=}" ;; esac
  [ "$prev" = "--server" ] && SERVER="$a"
  prev="$a"
done

node_ok() {
  command -v node >/dev/null 2>&1 &&
    node -e 'process.exit(+process.versions.node.split(".")[0] >= 18 ? 0 : 1)' >/dev/null 2>&1
}

sha256() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"; else shasum -a 256 "$1"; fi
}

mkdir -p "$DIR"
cd "$DIR"

if ! node_ok; then
  if [ ! -x "$DIR/node/bin/node" ]; then
    case "$(uname -s)" in
      Darwin) os=darwin ;;
      Linux) os=linux ;;
      *) fail "this runs on macOS and Linux; on Windows, use /contribute in a browser" ;;
    esac
    case "$(uname -m)" in
      arm64 | aarch64) arch=arm64 ;;
      x86_64 | amd64) arch=x64 ;;
      *) fail "nodejs.org has no Node.js build for $(uname -m)" ;;
    esac
    line=$(curl -fsSL "$NODE_DIST/SHASUMS256.txt" | grep " node-v[0-9.]*-$os-$arch\.tar\.gz\$") ||
      fail "couldn't find Node.js for $os-$arch at $NODE_DIST"
    sum=${line%% *}
    file=${line##* }
    say "no Node.js 18+ here, so fetching $file into $DIR/node (for this only)"
    curl -fsSLo "$file" "$NODE_DIST/$file"
    got=$(sha256 "$file")
    if [ "${got%% *}" != "$sum" ]; then
      rm -f "$file"
      fail "the Node.js download didn't match nodejs.org's checksum; stopping"
    fi
    rm -rf node node.tmp
    mkdir node.tmp
    tar -xzf "$file" -C node.tmp --strip-components 1
    mv node.tmp node
    rm -f "$file"
  fi
  PATH="$DIR/node/bin:$PATH"
  export PATH
fi

curl -fsSLo glamscribe-volunteer.mjs "$SERVER/volunteer/cli.mjs"
# (its own package.json, so npm doesn't climb to one in a parent folder)
[ -f package.json ] || printf '{ "private": true }\n' >package.json
npm install --silent --no-audit --no-fund "playwright@$PLAYWRIGHT"
PLAYWRIGHT_BROWSERS_PATH="${PLAYWRIGHT_BROWSERS_PATH:-$DIR/browsers}"
GLAMSCRIBE_PROFILE="${GLAMSCRIBE_PROFILE:-$DIR/profile}"
export PLAYWRIGHT_BROWSERS_PATH GLAMSCRIBE_PROFILE
# (full Chromium only: its headless shell, 200 MB, has no real GPU)
npx playwright install --no-shell chromium
exec node glamscribe-volunteer.mjs "$@"
