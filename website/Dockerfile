FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    HOST=0.0.0.0 \
    PORT=4545 \
    DATA_DIR=/app/data \
    DOWNLOADS_DIR=/app/downloads

WORKDIR /app

RUN pip install --no-cache-dir cryptography

COPY index.html styles.css app.js admin.html admin.css admin.js manifest.json server.py ./
COPY assets ./assets
COPY downloads ./downloads

RUN mkdir -p /app/data /app/downloads \
    && useradd --create-home --shell /usr/sbin/nologin tuner \
    && chown -R tuner:tuner /app

USER tuner

EXPOSE 4545

HEALTHCHECK --interval=30s --timeout=3s --start-period=5s --retries=3 \
  CMD python3 -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:4545/healthz', timeout=2)" || exit 1

CMD ["python3", "server.py"]
