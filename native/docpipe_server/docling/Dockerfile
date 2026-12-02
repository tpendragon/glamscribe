# docpipe_server (docling) — Linux/CPU (or CUDA) image. NOT built/tested.
# Build from native/docpipe_server/ so the shared app.py is in context:
#   docker build -f docling/Dockerfile -t docpipe-docling .
#   docker run --rm -p 8773:8773 -v hf-cache:/root/.cache/huggingface docpipe-docling
# No MLX / Apple Vision on Linux: app.py falls back automatically to
# DOCLING_OCR=rapidocr for docling-standard and granite-docling via transformers for docling-granite.
FROM python:3.12-slim
ENV PYTHONUNBUFFERED=1 UV_PROJECT_ENVIRONMENT=/app/.venv UV_LINK_MODE=copy \
    DOCPIPE_ENGINE=docling HOST=0.0.0.0 PORT=8773
COPY --from=ghcr.io/astral-sh/uv:0.13 /uv /usr/local/bin/uv
RUN apt-get update && apt-get install -y --no-install-recommends libgl1 libglib2.0-0 ca-certificates \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY docling/pyproject.toml docling/uv.lock ./
RUN uv sync --frozen --no-dev
COPY app.py ./
EXPOSE 8773
CMD ["/app/.venv/bin/python", "app.py"]
