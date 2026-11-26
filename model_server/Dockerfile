# Layout service (PP-DocLayoutV3 via transformers + CPU torch).
#   docker build -t ocr-layout model_server/
#   docker run -p 8765:8765 ocr-layout
# Build with --build-arg BAKE_WEIGHTS=0 to download weights at first start instead
# (then mount a volume at /root/.cache/huggingface to persist them).
FROM python:3.12-slim

COPY --from=ghcr.io/astral-sh/uv:0.13.9 /uv /usr/local/bin/uv

ENV UV_COMPILE_BYTECODE=1 \
    UV_LINK_MODE=copy \
    UV_PROJECT_ENVIRONMENT=/app/.venv \
    PATH=/app/.venv/bin:$PATH \
    HF_HOME=/root/.cache/huggingface \
    PYTHONUNBUFFERED=1

WORKDIR /app
COPY pyproject.toml uv.lock ./
RUN uv sync --frozen --no-dev --no-install-project

COPY layout.py app.py ./

ARG BAKE_WEIGHTS=1
RUN if [ "$BAKE_WEIGHTS" = "1" ]; then \
      python -c "from huggingface_hub import snapshot_download as s; s('PaddlePaddle/PP-DocLayoutV3_safetensors')"; \
    fi

ENV LAYOUT_DEVICE=auto PORT=8765
EXPOSE 8765
# Cloud Run sets $PORT; one worker per container (model is ~130 MB, inference is serialized).
CMD ["sh", "-c", "exec uvicorn app:app --host 0.0.0.0 --port ${PORT}"]
