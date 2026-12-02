# docpipe_server (mineru) — Linux/CPU (or CUDA) image. NOT built/tested.
# Build from native/docpipe_server/ so the shared app.py is in context:
#   docker build -f mineru/Dockerfile -t docpipe-mineru .
#   docker run --rm -p 8772:8772 -v hf-cache:/root/.cache/huggingface docpipe-mineru
# No MLX / Apple Vision on Linux: app.py falls back automatically to
# MINERU_BACKEND=transformers (torch). It is slow on CPU; use a CUDA base + vllm for real use.
FROM python:3.12-slim
ENV PYTHONUNBUFFERED=1 UV_PROJECT_ENVIRONMENT=/app/.venv UV_LINK_MODE=copy \
    DOCPIPE_ENGINE=mineru LOGURU_LEVEL=INFO HOST=0.0.0.0 PORT=8772
COPY --from=ghcr.io/astral-sh/uv:0.13 /uv /usr/local/bin/uv
RUN apt-get update && apt-get install -y --no-install-recommends libgl1 libglib2.0-0 ca-certificates \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY mineru/pyproject.toml mineru/uv.lock ./
RUN uv sync --frozen --no-dev
COPY app.py ./
EXPOSE 8772
CMD ["/app/.venv/bin/python", "app.py"]
