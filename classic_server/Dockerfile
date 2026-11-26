# Classic OCR service (Linux/CPU). Not built/tested yet.
# Default: Tesseract + RapidOCR (ONNX Runtime) only -> small image (~0.6-0.8 GB).
# Build with --build-arg WITH_PADDLE=1 to add paddlepaddle/PaddleOCR (+~1 GB) for the ppocrv6:* ids.
# applevision:* is macOS-only and unavailable in the container.
FROM python:3.12-slim

ARG WITH_PADDLE=0
ENV PYTHONUNBUFFERED=1 UV_PROJECT_ENVIRONMENT=/app/.venv UV_LINK_MODE=copy

RUN apt-get update && apt-get install -y --no-install-recommends \
        tesseract-ocr tesseract-ocr-eng tesseract-ocr-spa tesseract-ocr-rus tesseract-ocr-ukr \
        tesseract-ocr-ara tesseract-ocr-urd tesseract-ocr-fas tesseract-ocr-jpn tesseract-ocr-jpn-vert \
        tesseract-ocr-chi-tra tesseract-ocr-chi-tra-vert tesseract-ocr-script-arab \
        libgl1 libglib2.0-0 libgomp1 curl \
    && rm -rf /var/lib/apt/lists/*
COPY --from=ghcr.io/astral-sh/uv:0.13.9 /uv /usr/local/bin/uv

WORKDIR /app
COPY pyproject.toml uv.lock ./
RUN if [ "$WITH_PADDLE" = "1" ]; then uv sync --frozen --no-dev; else uv sync --frozen --no-dev --no-group paddle; fi
COPY app.py ./

# Optional: pre-fetch models at build time so the container works offline, e.g.
# RUN uv run --frozen python -c "import app; ..."  (models otherwise download on first request to /app/models)
EXPOSE 8771
CMD ["uv", "run", "--frozen", "--no-sync", "uvicorn", "app:app", "--host", "0.0.0.0", "--port", "8771"]
