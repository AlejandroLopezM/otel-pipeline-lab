"""
service-a — gateway de ordenes
Instrumentacion OpenTelemetry: auto (FastAPI + requests) + custom spans de negocio.
Emite los tres pilares: metricas, logs estructurados con trace_id y trazas.
"""
import os
import json
import time
import random
import logging

import requests
from fastapi import FastAPI, HTTPException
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
from opentelemetry.instrumentation.requests import RequestsInstrumentor
from opentelemetry.instrumentation.logging import LoggingInstrumentor

# ─────────────────────────────────────────────────────────────
# Configuracion
# ─────────────────────────────────────────────────────────────
SERVICE_NAME = "service-a"
SERVICE_VERSION = "1.0.0"
OTLP_ENDPOINT = os.getenv("OTEL_EXPORTER_OTLP_ENDPOINT", "http://otel-collector:4317")
SERVICE_B_URL = os.getenv("SERVICE_B_URL", "http://service-b:8000")
# Permite apagar la instrumentacion para el benchmark comparativo
OTEL_ENABLED = os.getenv("OTEL_ENABLED", "true").lower() == "true"

# ─────────────────────────────────────────────────────────────
# Resource: atributos semanticos comunes a las tres senales
# Siguen OTel Semantic Conventions v1.x
# ─────────────────────────────────────────────────────────────
resource = Resource.create({
    "service.name": SERVICE_NAME,
    "service.version": SERVICE_VERSION,
    "service.namespace": "ecommerce",
    "deployment.environment.name": os.getenv("ENVIRONMENT", "local"),
    "cloud.provider": os.getenv("CLOUD_PROVIDER", "local"),
    "cloud.region": os.getenv("CLOUD_REGION", "local"),
})

# ─────────────────────────────────────────────────────────────
# PILAR 3 — TRAZAS
# ─────────────────────────────────────────────────────────────
if OTEL_ENABLED:
    tracer_provider = TracerProvider(resource=resource)
    tracer_provider.add_span_processor(
        BatchSpanProcessor(OTLPSpanExporter(endpoint=OTLP_ENDPOINT, insecure=True))
    )
    trace.set_tracer_provider(tracer_provider)

tracer = trace.get_tracer(SERVICE_NAME, SERVICE_VERSION)

# ─────────────────────────────────────────────────────────────
# PILAR 1 — METRICAS
# ─────────────────────────────────────────────────────────────
if OTEL_ENABLED:
    metric_reader = PeriodicExportingMetricReader(
        OTLPMetricExporter(endpoint=OTLP_ENDPOINT, insecure=True),
        export_interval_millis=5000,
    )
    metrics.set_meter_provider(MeterProvider(resource=resource, metric_readers=[metric_reader]))

meter = metrics.get_meter(SERVICE_NAME, SERVICE_VERSION)

orders_counter = meter.create_counter(
    "ecommerce.orders.created",
    unit="1",
    description="Total de ordenes creadas",
)
order_value_hist = meter.create_histogram(
    "ecommerce.order.value",
    unit="USD",
    description="Distribucion del valor de las ordenes",
)
checkout_latency = meter.create_histogram(
    "ecommerce.checkout.duration",
    unit="ms",
    description="Latencia del proceso de checkout",
)

# ─────────────────────────────────────────────────────────────
# PILAR 2 — LOGS estructurados en JSON con trace_id y span_id
# ─────────────────────────────────────────────────────────────
class TraceContextJSONFormatter(logging.Formatter):
    """Inyecta trace_id y span_id en cada linea de log, en formato JSON.

    Este es el mecanismo que habilita la correlacion cross-signal:
    el mismo trace_id que viaja en la traza aparece en el log.
    """
    def format(self, record):
        span = trace.get_current_span()
        ctx = span.get_span_context()
        payload = {
            "timestamp": self.formatTime(record, "%Y-%m-%dT%H:%M:%S"),
            "severity": record.levelname,
            "service.name": SERVICE_NAME,
            "message": record.getMessage(),
            "trace_id": format(ctx.trace_id, "032x") if ctx.is_valid else None,
            "span_id": format(ctx.span_id, "016x") if ctx.is_valid else None,
        }
        if record.exc_info:
            payload["exception"] = self.formatException(record.exc_info)
        return json.dumps(payload)


handler = logging.StreamHandler()
handler.setFormatter(TraceContextJSONFormatter())
logger = logging.getLogger(SERVICE_NAME)
logger.setLevel(logging.INFO)
logger.handlers = [handler]
logger.propagate = False

if OTEL_ENABLED:
    LoggingInstrumentor().instrument(set_logging_format=False)

# ─────────────────────────────────────────────────────────────
# App
# ─────────────────────────────────────────────────────────────
app = FastAPI(title="service-a", version=SERVICE_VERSION)

if OTEL_ENABLED:
    # Auto-instrumentacion: cubre las fronteras tecnicas sin tocar logica de negocio
    FastAPIInstrumentor.instrument_app(app, excluded_urls="healthz,metrics")
    RequestsInstrumentor().instrument()


@app.get("/healthz")
def healthz():
    """Health check. Se excluye de la instrumentacion y el Collector lo filtra."""
    return {"status": "ok"}


@app.post("/checkout")
def checkout():
    """Flujo de checkout: valida carrito, llama a service-b para el pago.

    Aqui se combinan los dos enfoques de instrumentacion:
      - automatica para el request HTTP entrante y la llamada saliente
      - manual (custom spans) para los eventos de negocio
    """
    t0 = time.time()

    # ── Custom span de negocio: validacion del carrito ──
    with tracer.start_as_current_span("validar_carrito") as span:
        cart_value = round(random.uniform(20, 500), 2)
        items = random.randint(1, 8)

        # Atributos semanticos bajo namespace propio 'ecommerce'
        span.set_attribute("ecommerce.cart.value", cart_value)
        span.set_attribute("ecommerce.cart.items", items)
        span.set_attribute("ecommerce.checkout.step", "validacion")

        logger.info(f"Carrito validado: {items} items por USD {cart_value}")
        time.sleep(random.uniform(0.005, 0.02))

    # ── Llamada a service-b (auto-instrumentada, propaga W3C TraceContext) ──
    try:
        with tracer.start_as_current_span("procesar_pago") as span:
            span.set_attribute("ecommerce.checkout.step", "pago")
            span.set_attribute("ecommerce.payment.method", "credit_card")

            resp = requests.post(
                f"{SERVICE_B_URL}/payment",
                json={"amount": cart_value},
                timeout=5,
            )

            if resp.status_code >= 500:
                span.set_attribute("ecommerce.payment.declined_reason", "gateway_error")
                logger.error(f"Pago rechazado por el gateway: HTTP {resp.status_code}")
                raise HTTPException(status_code=502, detail="Payment gateway error")

            payment = resp.json()
            span.set_attribute("ecommerce.payment.id", payment.get("payment_id", ""))

    except requests.RequestException as exc:
        logger.error(f"Fallo de comunicacion con service-b: {exc}")
        raise HTTPException(status_code=503, detail="Service B unavailable")

    # ── Metricas de negocio ──
    duration_ms = (time.time() - t0) * 1000
    orders_counter.add(1, {"ecommerce.payment.method": "credit_card"})
    order_value_hist.record(cart_value)
    checkout_latency.record(duration_ms)

    logger.info(f"Checkout completado en {duration_ms:.1f} ms")

    return JSONResponse({
        "status": "confirmed",
        "cart_value": cart_value,
        "items": items,
        "duration_ms": round(duration_ms, 1),
    })


@app.get("/orders")
def list_orders():
    """Endpoint de consulta, mas liviano que el checkout."""
    with tracer.start_as_current_span("consultar_ordenes") as span:
        span.set_attribute("ecommerce.checkout.step", "consulta")
        time.sleep(random.uniform(0.002, 0.01))
        logger.info("Listado de ordenes consultado")
    return {"orders": [{"id": i, "status": "confirmed"} for i in range(1, 6)]}


# Modulo C - Golden Signals de Seguridad
from security_module import router as security_router
app.include_router(security_router)


# Modulo C - Golden Signals de Seguridad
from security_module import router as security_router
app.include_router(security_router)
