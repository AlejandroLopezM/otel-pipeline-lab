FROM python:3.12-slim AS builder
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir --user -r requirements.txt

FROM python:3.12-slim
RUN groupadd -r otel && useradd -r -g otel otel
WORKDIR /app
COPY --from=builder /root/.local /home/otel/.local
COPY main.py security_module.py ./
RUN chown -R otel:otel /app
ENV PATH=/home/otel/.local/bin:$PATH \
    PYTHONUNBUFFERED=1
USER otel
EXPOSE 8000
HEALTHCHECK --interval=15s --timeout=3s --start-period=10s \
  CMD python -c "import urllib.request;urllib.request.urlopen('http://localhost:8000/healthz')" || exit 1
CMD ["uvicorn", "main:app", "--host", "0.0.0.0", "--port", "8000"]
