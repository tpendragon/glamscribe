# NDL Kotenseki OCR-Lite HTTP service (CPU only). Not built/tested yet.
#   docker build -t kotenocr-server .
#   docker run --rm -p 8770:8770 kotenocr-server
FROM python:3.12-slim

ENV PYTHONUNBUFFERED=1 \
    UV_PROJECT_ENVIRONMENT=/app/.venv \
    UV_LINK_MODE=copy
COPY --from=ghcr.io/astral-sh/uv:0.5 /uv /usr/local/bin/uv
RUN apt-get update && apt-get install -y --no-install-recommends git ca-certificates \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY pyproject.toml uv.lock ./
RUN uv sync --frozen --no-dev

# Upstream code + ONNX models (models are committed in the upstream repo, ~160 MB).
# Pin the commit that was tested.
ARG KOTENOCR_LITE_REF=39e076f3807840e44256eb8d0796301192a15b73
RUN git clone https://github.com/ndl-lab/ndlkotenocr-lite.git vendor/ndlkotenocr-lite \
    && git -C vendor/ndlkotenocr-lite checkout "$KOTENOCR_LITE_REF" \
    && rm -rf vendor/ndlkotenocr-lite/.git vendor/ndlkotenocr-lite/resource vendor/ndlkotenocr-lite/ndlkotenocr-lite-gui

COPY app.py ./
EXPOSE 8770
CMD ["/app/.venv/bin/uvicorn", "app:app", "--host", "0.0.0.0", "--port", "8770"]
