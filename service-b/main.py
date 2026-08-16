"""
service-b — procesador de pagos
Recibe el contexto W3C TraceContext propagado desde service-a y lo continua.
Incluye acceso a base de datos auto-instrumentado (SQLite via SQLAlchemy).
"""
import os
import json
import time
import random
import logging
import sqlite3

from fastapi import FastAPI
from fastapi.responses import JSONResponse

from opentelemetry import trace, metrics
from opentelemetry.sdk.resources import Resource
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.sdk.trace.export import BatchSpanProcessor
from opentelemetry.sdk.metrics import MeterProvider
from opentelemetry.sdk.metrics.export import PeriodicExportingMetricReader
from opentelemetry.exporter.otlp.proto.grpc.trace_exporter import OTLPSpanExporter
from opentelemetry.exporter.otlp.proto.grpc.metric_exporter import OTLPMetricExporter
from opentelemetry.instrumentation.fastapi import FastAPIInstrumentor
from opentelemetry.instrumentation.sqlite3 import SQLite3Instrumentor
from opentelemetry.instrumentation.logging import LoggingInstrumentor

SERVICE_NAME = "service-b"
SERVICE_VERSION = "1.0.0"
OTLP_ENDPOINT = os.getenv("OTEL_EXPORTER_OTLP_ENDPOINT", "http://otel-collector:4317")
OTEL_ENABLED = os.getenv("OTEL_ENABLED", "true").lower() == "true"
DB_PATH = os.getenv("DB_PATH", "/tmp/payments.db")

resource = Resource.create({
    "service.name": SERVICE_NAME,
    "service.version": SERVICE_VERSION,
    "service.namespace": "ecommerce",
    "deployment.environment.name": os.getenv("ENVIRONMENT", "local"),
    "cloud.provider": os.getenv("CLOUD_PROVIDER", "local"),
    "cloud.region": os.getenv("CLOUD_REGION", "local"),
})

# ── Trazas ──
if OTEL_ENABLED:
    tp = TracerProvider(resource=resource)
    tp.add_span_processor(BatchSpanProcessor(OTLPSpanExporter(endpoint=OTLP_ENDPOINT, insecure=True)))
    trace.set_tracer_provider(tp)

tracer = trace.get_tracer(SERVICE_NAME, SERVICE_VERSION)

# ── Metricas ──
if OTEL_ENABLED:
    reader = PeriodicExportingMetricReader(
        OTLPMetricExporter(endpoint=OTLP_ENDPOINT, insecure=True),
        export_interval_millis=5000,
    )
    metrics.set_meter_provider(MeterProvider(resource=resource, metric_readers=[reader]))

meter = metrics.get_meter(SERVICE_NAME, SERVICE_VERSION)

payments_counter = meter.create_counter(
    "ecommerce.payments.processed",
    unit="1",
    description="Pagos procesados por resultado",
)
db_latency = meter.create_histogram(
    "ecommerce.db.query.duration",
    unit="ms",
    description="Latencia de las consultas a base de datos",
)


# ── Logs estructurados con trace_id ──
class TraceContextJSONFormatter(logging.Formatter):
    def format(self, record):
        ctx = trace.get_current_span().get_span_context()
        return json.dumps({
            "timestamp": self.formatTime(record, "%Y-%m-%dT%H:%M:%S"),
            "severity": record.levelname,
            "service.name": SERVICE_NAME,
            "message": record.getMessage(),
            "trace_id": format(ctx.trace_id, "032x") if ctx.is_valid else None,
            "span_id": format(ctx.span_id, "016x") if ctx.is_valid else None,
        })


h = logging.StreamHandler()
h.setFormatter(TraceContextJSONFormatter())
logger = logging.getLogger(SERVICE_NAME)
logger.setLevel(logging.INFO)
logger.handlers = [h]
logger.propagate = False

if OTEL_ENABLED:
    LoggingInstrumentor().instrument(set_logging_format=False)
    SQLite3Instrumentor().instrument()


def init_db():
    conn = sqlite3.connect(DB_PATH)
    conn.execute("""
        CREATE TABLE IF NOT EXISTS payments (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            amount REAL NOT NULL,
            status TEXT NOT NULL,
            created_at TEXT DEFAULT CURRENT_TIMESTAMP
        )
    """)
    conn.commit()
    conn.close()


app = FastAPI(title="service-b", version=SERVICE_VERSION)

if OTEL_ENABLED:
    FastAPIInstrumentor.instrument_app(app, excluded_urls="healthz")

# La tabla se crea al importar el modulo para que exista
# antes de atender la primera peticion, sin depender del evento startup
init_db()
logger.info("service-b iniciado, base de datos lista")


@app.get("/healthz")
def healthz():
    return {"status": "ok"}


@app.post("/payment")
async def process_payment(payload: dict):
    """Procesa un pago y lo persiste.

    El span que se crea aqui es hijo del span de service-a porque el
    contexto viajo en el header traceparent (W3C TraceContext).
    """
    amount = payload.get("amount", 0)

    with tracer.start_as_current_span("autorizar_pago") as span:
        span.set_attribute("ecommerce.payment.amount", amount)
        span.set_attribute("ecommerce.payment.method", "credit_card")

        # Simula la latencia de una pasarela externa
        time.sleep(random.uniform(0.01, 0.04))

        # 3 % de rechazos para generar trazas con error reales
        approved = random.random() > 0.03
        status = "approved" if approved else "declined"
        span.set_attribute("ecommerce.payment.status", status)

        if not approved:
            span.set_attribute("ecommerce.payment.declined_reason", "insufficient_funds")
            span.set_status(trace.Status(trace.StatusCode.ERROR, "Pago rechazado"))
            logger.error(f"Pago rechazado por fondos insuficientes, monto USD {amount}")

    # ── Escritura en base de datos (auto-instrumentada) ──
    t0 = time.time()
    with tracer.start_as_current_span("persistir_pago") as span:
        span.set_attribute("db.system.name", "sqlite")
        span.set_attribute("db.operation.name", "INSERT")
        span.set_attribute("db.collection.name", "payments")

        conn = sqlite3.connect(DB_PATH)
        cur = conn.cursor()
        cur.execute("INSERT INTO payments (amount, status) VALUES (?, ?)", (amount, status))
        payment_id = cur.lastrowid
        conn.commit()
        conn.close()

    db_ms = (time.time() - t0) * 1000
    db_latency.record(db_ms)
    payments_counter.add(1, {"ecommerce.payment.status": status})

    logger.info(f"Pago {payment_id} registrado con estado {status} en {db_ms:.1f} ms")

    if not approved:
        return JSONResponse(
            status_code=402,
            content={"payment_id": payment_id, "status": status, "reason": "insufficient_funds"},
        )

    return {"payment_id": payment_id, "status": status, "amount": amount}
