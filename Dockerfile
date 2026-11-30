# OCR coordinator image: a Phoenix release plus the page models it serves to
# volunteers (router, script and layout ONNX, at /models/router and
# /models/layout; volunteers run them, the coordinator reads only their label
# lists) and the volunteer browser worker. Runs anywhere that runs containers; fly.toml
# is one deployment of it.
#
# We use Debian instead of Alpine to avoid DNS resolution issues in
# production, and because the Ortex NIF links glibc.
#
#   - https://hub.docker.com/r/hexpm/elixir/tags - for the build image
#   - https://hub.docker.com/_/debian?tab=tags - for the release image
#   - https://pkgs.org/ - resource for finding needed packages
#
# Elixir/OTP match .tool-versions.
#
# renovate: datasource=hexpm-bob depName=elixir
ARG ELIXIR_VERSION=1.19.5
# renovate: datasource=github-tags depName=erlang packageName=erlang/otp
ARG OTP_VERSION=27.3.4.16
# renovate: datasource=docker depName=debian packageName=debian
ARG DEBIAN_VERSION=trixie-20260824-slim
# Ortex (a dependency: command-line volunteers run the page models with it)
# compiles a Rust NIF, and its `ort` crate downloads ONNX Runtime.
# Matches devbox.json.
# renovate: datasource=github-tags depName=rust packageName=rust-lang/rust
ARG RUST_VERSION=1.98.1
# Only used to install the browser worker's npm packages.
# renovate: datasource=node-version depName=node
ARG NODE_VERSION=26.13.1

ARG BUILDER_IMAGE="hexpm/elixir:${ELIXIR_VERSION}-erlang-${OTP_VERSION}-debian-${DEBIAN_VERSION}"
ARG RUNNER_IMAGE="debian:${DEBIAN_VERSION}"
ARG NODE_IMAGE="node:${NODE_VERSION}-trixie-slim"

# ---------------------------------------------------------------------------
# base: toolchain + compiled prod dependencies (shared by models and builder)
FROM ${BUILDER_IMAGE} AS base

ARG RUST_VERSION

# install build dependencies (git: heroicons/daisyui are git deps)
RUN apt-get update -y && apt-get install -y build-essential git curl ca-certificates \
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
# models: the page models from Hugging Face (tpendragon/ocr-runner-page-models),
# sha256-checked against llama/weights.json. Only the downloader is compiled
# here, so this layer is rebuilt only when the manifest or downloader change.
FROM base AS models

COPY llama/weights.json llama/
# the downloader and the one module it calls (OcrRunner.HTTP builds its Req
# requests); test/ocr_runner/dockerfile_test.exs keeps this list complete
COPY lib/ocr_runner/weights.ex lib/ocr_runner/http.ex lib/ocr_runner/
COPY lib/mix/tasks/ocr.fetch_models.ex lib/mix/tasks/
RUN mix ocr.fetch_models page-models --root /models

# ---------------------------------------------------------------------------
# browser_worker: npm packages the volunteer worker imports in the browser
# (onnxruntime-web, transformers.js). Node-only packages (playwright for the
# benches, onnxruntime-node and sharp pulled in by transformers.js) are
# removed; model folders never enter the image, browsers fetch weights from
# Hugging Face.
FROM ${NODE_IMAGE} AS browser_worker

WORKDIR /browser_worker
COPY browser_worker/package.json browser_worker/package-lock.json ./
RUN npm ci --omit=dev --ignore-scripts --no-audit --no-fund \
    && rm -rf node_modules/playwright node_modules/playwright-core \
              node_modules/onnxruntime-node node_modules/sharp node_modules/@img \
              node_modules/.bin
COPY browser_worker/*.js browser_worker/index.html ./

# ---------------------------------------------------------------------------
# builder: the release
FROM base AS builder

COPY priv priv

COPY lib lib

# prompt files read at compile time by OcrRunner.Models
COPY vlm_server/prompts vlm_server/prompts

COPY assets assets

# Compile the release
RUN mix compile

# Runtime data under priv/data (OcrRunner.Paths, data_root: :priv): page
# models, the eval set (page lists + ground truth), the eval routing key and
# the browser worker.
COPY --from=models /models priv/data
COPY evals/ priv/data/evals/
COPY router/data/eval_key.json priv/data/router/data/
COPY --from=browser_worker /browser_worker priv/data/browser_worker

# compile assets
RUN mix assets.setup && mix assets.deploy

# Changes to config/runtime.exs don't require recompiling the code
COPY config/runtime.exs config/

COPY rel rel
RUN mix release

# ---------------------------------------------------------------------------
# start a new build stage so that the final image will only contain
# the compiled release and other runtime necessities
FROM ${RUNNER_IMAGE}

RUN apt-get update -y && \
  apt-get install -y libstdc++6 libgcc-s1 openssl libncurses6 locales ca-certificates \
  && apt-get clean && rm -f /var/lib/apt/lists/*_*

# Set the locale
RUN sed -i '/en_US.UTF-8/s/^# //g' /etc/locale.gen && locale-gen

ENV LANG=en_US.UTF-8
ENV LANGUAGE=en_US:en
ENV LC_ALL=en_US.UTF-8

WORKDIR "/app"
RUN chown nobody /app

# set runner ENV
ENV MIX_ENV="prod"
# The HTTP port (fly.toml's internal_port); override with -e PORT=...
ENV PORT=8080

# Only copy the final release from the build stage
COPY --from=builder --chown=nobody:root /app/_build/${MIX_ENV}/rel/ocr_runner ./

USER nobody

EXPOSE 8080

# If using an environment that doesn't automatically reap zombie processes, it is
# advised to add an init process such as tini via `apt-get install`
# above and adding an entrypoint. See https://github.com/krallin/tini for details
# ENTRYPOINT ["/tini", "--"]

CMD ["/app/bin/server"]
