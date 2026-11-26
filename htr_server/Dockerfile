# Kraken HTR service (Linux/CPU). Not built/tested yet.
# Models are NOT baked in by default: mount ./models at /app/models, or build with --build-arg FETCH_MODELS=core|all.
FROM python:3.12-slim

ARG FETCH_MODELS=none
ENV PYTHONUNBUFFERED=1 UV_PROJECT_ENVIRONMENT=/app/.venv UV_LINK_MODE=copy KRAKEN_DEVICE=cpu

RUN apt-get update && apt-get install -y --no-install-recommends libgl1 libglib2.0-0 libgomp1 curl \
    && rm -rf /var/lib/apt/lists/*
COPY --from=ghcr.io/astral-sh/uv:0.13.9 /uv /usr/local/bin/uv

WORKDIR /app
COPY pyproject.toml uv.lock ./
# NB: on Linux this pulls the default (CUDA) torch wheel; for a slim CPU image add a
# [tool.uv.sources] torch index pointing at https://download.pytorch.org/whl/cpu.
RUN uv sync --frozen --no-dev
COPY app.py fetch_models.sh ./
RUN if [ "$FETCH_MODELS" != "none" ]; then ./fetch_models.sh "$FETCH_MODELS"; fi

EXPOSE 8774
CMD ["uv", "run", "--frozen", "--no-sync", "uvicorn", "app:app", "--host", "0.0.0.0", "--port", "8774"]
