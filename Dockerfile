# OCR coordinator image: a Phoenix release plus the volunteer browser worker.
# Volunteers fetch the page models (router, script and layout ONNX) from
# Hugging Face; the coordinator only reads the two label files that say how
# to decode their outputs. Runs anywhere that runs containers; fly.toml
# is one deployment of it.
#
# We use Debian instead of Alpine to avoid DNS resolution issues in
# production, and because the Ortex NIF links glibc.
#
#   - https://hub.docker.com/r/hexpm/elixir/tags - for the build image
#   - https://github.com/GoogleContainerTools/distroless - for the release
#     image: glibc, libstdc++, OpenSSL and CA certificates, no shell and no
#     package manager, so far less for a scanner to find. The libraries the
#     release links beyond those are copied from the build image along with
#     their dpkg records, so scanners still see them.
#
# Elixir/OTP match .tool-versions.
#
# renovate: datasource=hexpm-bob depName=elixir
ARG ELIXIR_VERSION=1.20.5
# renovate: datasource=github-tags depName=erlang packageName=erlang/otp
ARG OTP_VERSION=29.2.1
# renovate: datasource=docker depName=debian packageName=debian
ARG DEBIAN_VERSION=trixie-20261218-slim
# Ortex (a dependency: command-line volunteers run the page models with it)
# compiles a Rust NIF, and its `ort` crate downloads ONNX Runtime.
# Matches devbox.json.
# renovate: datasource=github-tags depName=rust packageName=rust-lang/rust
ARG RUST_VERSION=1.100.1
# Only used to install the browser worker's npm packages.
# renovate: datasource=node-version depName=node
ARG NODE_VERSION=26.15.1

ARG BUILDER_IMAGE="hexpm/elixir:${ELIXIR_VERSION}-erlang-${OTP_VERSION}-debian-${DEBIAN_VERSION}"
ARG NODE_IMAGE="node:${NODE_VERSION}-trixie-slim"

# The release image. Its tag moves with Debian security updates; Renovate
# updates the digest.
FROM gcr.io/distroless/cc-debian13:nonroot@sha256:147226966a55b5d45e282d5c504872f2b0abcc2ef2a3a7eba44f8e175f872bdd AS runner

# ---------------------------------------------------------------------------
# base: toolchain + compiled prod dependencies
FROM ${BUILDER_IMAGE} AS base

ARG RUST_VERSION

# install build dependencies (git: heroicons/daisyui are git deps)
RUN apt-get update -y && apt-get upgrade -y \
    && apt-get install -y build-essential git curl ca-certificates \
    && apt-get clean && rm -f /var/lib/apt/lists/*_*

ENV RUSTUP_HOME=/usr/local/rustup \
    CARGO_HOME=/usr/local/cargo \
    PATH=/usr/local/cargo/bin:$PATH
RUN curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs \
      | sh -s -- -y --no-modify-path --profile minimal --default-toolchain "${RUST_VERSION}" \
    && rustc --version

# prepare build dir
WORKDIR /app

# install hex + rebar
RUN mix local.hex --force && \
    mix local.rebar --force

# set build ENV
ENV MIX_ENV="prod"

# install mix dependencies
COPY mix.exs mix.lock ./
RUN mix deps.get --only $MIX_ENV
RUN mkdir config

# copy compile-time config files before we compile dependencies
# to ensure any relevant config change will trigger the dependencies
# to be re-compiled.
COPY config/config.exs config/${MIX_ENV}.exs config/
RUN mix deps.compile

# ---------------------------------------------------------------------------
# browser_worker: npm packages the volunteer worker imports in the browser
# (onnxruntime-web, transformers.js). Node-only packages (playwright for the
# benches, onnxruntime-node and sharp pulled in by transformers.js) are
# removed; model folders never enter the image, browsers fetch weights from
# Hugging Face, and onnxruntime-web's .wasm (15-30 MB each) from jsDelivr
# (browser_worker/ort_cdn.js).
FROM ${NODE_IMAGE} AS browser_worker

WORKDIR /browser_worker
COPY browser_worker/package.json browser_worker/package-lock.json ./
RUN npm ci --omit=dev --ignore-scripts --no-audit --no-fund \
    && rm -rf node_modules/playwright node_modules/playwright-core \
              node_modules/onnxruntime-node node_modules/sharp node_modules/@img \
              node_modules/.bin \
    && find node_modules -name '*.wasm' -delete
# (cli.sh and cli.mjs: the terminal volunteer, which /contribute's command fetches)
COPY browser_worker/*.js browser_worker/cli.mjs browser_worker/cli.sh browser_worker/index.html ./
# kraken.js's Python (kraken's line finding, run on Pyodide)
COPY browser_worker/kocr ./kocr

# ---------------------------------------------------------------------------
# builder: the release
FROM base AS builder

COPY priv priv

COPY lib lib

# prompt files read at compile time by GlamScribe.Models
COPY priv/prompts priv/prompts

COPY assets assets

# Compile the release
RUN mix compile

# Runtime data under priv/data (GlamScribe.Paths, data_root: :priv): the page
# models' label files (decoding volunteers' classifications), the eval set
# (page lists + ground truth), the eval routing key and the browser worker.
COPY router/model/labels.json router/model/script_labels.json priv/data/router/model/
COPY evals/ priv/data/evals/
COPY router/data/eval_key.json priv/data/router/data/
COPY --from=browser_worker /browser_worker priv/data/browser_worker

# compile assets
RUN mix assets.setup && mix assets.deploy

# Changes to config/runtime.exs don't require recompiling the code
COPY config/runtime.exs config/

RUN mix release

# The runner has no shell to run bin/glam_scribe, so its entrypoint calls
# erlexec as that script would: fixed paths to the ERTS and the release
# version, and no baked-in cookie (GlamScribe.Distribution derives one).
RUN cd /app/_build/${MIX_ENV}/rel/glam_scribe && \
    ln -s erts-* erts && \
    ln -s "$(cut -d' ' -f2 releases/start_erl.data)" releases/current && \
    rm -r releases/COOKIE bin

# Shared libraries the release (ERTS, crypto, NIFs) links that the runner
# lacks, as whole Debian packages with their dpkg status, so Grype and the
# like see their versions. Fails the build if a library can't be found.
COPY --from=runner /usr/lib /runner-usr-lib
RUN set -e; \
    libdir="$(uname -m)-linux-gnu"; \
    statusdir=/runtime-libs/var/lib/dpkg/status.d; \
    mkdir -p "$statusdir"; \
    cd /app/_build/${MIX_ENV}/rel/glam_scribe; \
    find . -type f \( -name '*.so*' -o -path './erts-*/bin/*' \) \
      -exec ldd {} \; 2>/dev/null > /tmp/ldd.txt || true; \
    if grep 'not found' /tmp/ldd.txt; then exit 1; fi; \
    awk '/=> \//{print $3}' /tmp/ldd.txt | sort -u | while read -r lib; do \
      [ -e "/runner-usr-lib/$libdir/$(basename "$lib")" ] && continue; \
      pkg="$(dpkg -S "$(readlink -f "$lib")" | cut -d: -f1)"; \
      [ -e "$statusdir/$pkg" ] && continue; \
      echo "copying $pkg for $lib"; \
      dpkg -L "$pkg" | while read -r f; do \
        if [ -f "$f" ] || [ -L "$f" ]; then cp -a --parents "$f" /runtime-libs/; fi; \
      done; \
      dpkg-query -s "$pkg" > "$statusdir/$pkg"; \
      cp "$(dpkg-query --control-path "$pkg" md5sums)" "$statusdir/$pkg.md5sums"; \
    done

# ---------------------------------------------------------------------------
# the final image: the release and the libraries it needs on distroless
FROM runner

COPY --from=builder /runtime-libs/ /

WORKDIR /app

COPY --from=builder --chown=nonroot:nonroot /app/_build/prod/rel/glam_scribe ./

# What bin/glam_scribe would set. The HTTP port is fly.toml's internal_port;
# override with -e PORT=...
ENV LANG=C.UTF-8 \
    MIX_ENV=prod \
    PHX_SERVER=true \
    PORT=8080 \
    ROOTDIR=/app \
    BINDIR=/app/erts/bin \
    EMU=beam \
    PROGNAME=erl \
    RELEASE_ROOT=/app \
    RELEASE_NAME=glam_scribe \
    RELEASE_MODE=embedded \
    RELEASE_TMP=/tmp \
    RELEASE_SYS_CONFIG=/app/releases/current/sys

EXPOSE 8080

# Boot arguments follow the entrypoint: the default serves the site; a task
# replaces them (docs/deploy.md), e.g. fly.toml's release_command:
#   -boot /app/releases/current/start_clean -extra --eval "GlamScribe.Release.setup()"
ENTRYPOINT ["/app/erts/bin/erlexec", "-noshell", "+fnu", "-s", "elixir", "start_cli", \
            "-config", "/app/releases/current/sys", \
            "-boot_var", "RELEASE_LIB", "/app/lib", \
            "-args_file", "/app/releases/current/vm.args"]

CMD ["-mode", "embedded", "-boot", "/app/releases/current/start", "-extra", "--no-halt"]
