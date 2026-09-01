"""
data-service — capa de acceso a datos
Tercer microservicio del laboratorio integrador.

Implementa las OTel Database Semantic Conventions v1.x sobre PostgreSQL
y expone una variable de entorno CHAOS_ERROR_RATE que permite inyectar
una tasa de error controlada sin modificar el codigo (Experimento 2).
"""
import os
import json
import time
import random
import logging

import psycopg2
from psycopg2 import pool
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
from opentelemetry.instrumentation.psycopg2 import Psycopg2Instrumentor
from opentelemetry.instrumentation.logging import LoggingInstrumentor

# ─────────────────────────────────────────────────────────────
SERVICE_NAME = "data-service"
SERVICE_VERSION = "1.0.0"
OTLP_ENDPOINT = os.getenv("OTEL_EXPORTER_OTLP_ENDPOINT", "http://otel-collector:4317")
OTEL_ENABLED = os.getenv("OTEL_ENABLED", "true").lower() == "true"

# Inyeccion de fallo controlada — Experimento 2 del Modulo D
CHAOS_ERROR_RATE = float(os.getenv("CHAOS_ERROR_RATE", "0"))

DB_HOST = os.getenv("DB_HOST", "postgres")
DB_NAME = os.getenv("DB_NAME", "ecommerce")
DB_USER = os.getenv("DB_USER", "otel")
DB_PASS = os.getenv("DB_PASSWORD", "otel2026")

# ─────────────────────────────────────────────────────────────
# Resource — atributos comunes a las tres senales
# ─────────────────────────────────────────────────────────────
resource = Resource.create({
    "service.name": SERVICE_NAME,
    "service.version": SERVICE_VERSION,
    "service.namespace": "ecommerce",
    "deployment.environment.name": os.getenv("ENVIRONMENT", "local"),
    "cloud.provider": os.getenv("CLOUD_PROVIDER", "local"),
    "cloud.region": os.getenv("CLOUD_REGION", "local"),
})

if OTEL_ENABLED:
    tp = TracerProvider(resource=resource)
    tp.add_span_processor(BatchSpanProcessor(OTLPSpanExporter(endpoint=OTLP_ENDPOINT, insecure=True)))
    trace.set_tracer_provider(tp)

    reader = PeriodicExportingMetricReader(
        OTLPMetricExporter(endpoint=OTLP_ENDPOINT, insecure=True),
        export_interval_millis=5000,
    )
    metrics.set_meter_provider(MeterProvider(resource=resource, metric_readers=[reader]))

tracer = trace.get_tracer(SERVICE_NAME, SERVICE_VERSION)
meter = metrics.get_meter(SERVICE_NAME, SERVICE_VERSION)

# ─────────────────────────────────────────────────────────────
# Metricas
# ─────────────────────────────────────────────────────────────
db_queries = meter.create_counter(
    "ecommerce.db.queries",
    unit="1",
    description="Consultas ejecutadas por operacion y resultado",
)
db_duration = meter.create_histogram(
    "ecommerce.db.operation.duration",
    unit="ms",
    description="Latencia de las operaciones de base de datos",
)
pool_usage = meter.create_up_down_counter(
    "ecommerce.db.pool.connections",
    unit="1",
    description="Conexiones en uso del pool",
)


# ─────────────────────────────────────────────────────────────
# Logs estructurados con trace_id
# ─────────────────────────────────────────────────────────────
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
    Psycopg2Instrumentor().instrument(enable_commenter=True)

# ─────────────────────────────────────────────────────────────
# Pool de conexiones
# ─────────────────────────────────────────────────────────────
db_pool = None


def init_pool(reintentos: int = 15):
    """Crea el pool con reintentos, porque Postgres tarda en aceptar conexiones."""
    global db_pool
    for intento in range(reintentos):
        try:
            db_pool = pool.SimpleConnectionPool(
                1, 10,
                host=DB_HOST, database=DB_NAME,
                user=DB_USER, password=DB_PASS,
            )
            _crear_esquema()
            logger.info(f"Pool de conexiones listo tras {intento + 1} intento(s)")
            return
        except Exception as exc:
            if intento == reintentos - 1:
                logger.error(f"No fue posible conectar a la base de datos: {exc}")
                raise
            time.sleep(2)


def _crear_esquema():
    conn = db_pool.getconn()
    try:
        with conn.cursor() as cur:
            cur.execute("""
                CREATE TABLE IF NOT EXISTS inventory (
                    product_id   VARCHAR(50) PRIMARY KEY,
                    name         VARCHAR(200) NOT NULL,
                    stock        INTEGER NOT NULL DEFAULT 0,
                    price        NUMERIC(10,2) NOT NULL,
                    updated_at   TIMESTAMP DEFAULT CURRENT_TIMESTAMP
                )
            """)
            cur.execute("""
                CREATE TABLE IF NOT EXISTS audit_log (
                    id          SERIAL PRIMARY KEY,
                    operation   VARCHAR(50) NOT NULL,
                    trace_id    VARCHAR(32),
                    created_at  TIMESTAMP DEFAULT CURRENT_TIMESTAMP
                )
            """)
            for i in range(1, 21):
                cur.execute(
                    "INSERT INTO inventory (product_id, name, stock, price) "
                    "VALUES (%s, %s, %s, %s) ON CONFLICT (product_id) DO NOTHING",
                    (f"prod-{i:03d}", f"Producto {i}", random.randint(10, 500),
                     round(random.uniform(9.99, 499.99), 2)),
                )
        conn.commit()
    finally:
        db_pool.putconn(conn)


def _span_db(span, operacion: str, tabla: str, query: str):
    """Aplica las OTel Database Semantic Conventions v1.x al span.

    La consulta se registra parametrizada, nunca con los valores reales,
    para no filtrar datos personales hacia la telemetria.
    """
    span.set_attribute("db.system.name", "postgresql")
    span.set_attribute("db.namespace", DB_NAME)
    span.set_attribute("db.operation.name", operacion)
    span.set_attribute("db.collection.name", tabla)
    span.set_attribute("db.query.text", query)
    span.set_attribute("server.address", DB_HOST)
    span.set_attribute("server.port", 5432)
    span.set_attribute("network.protocol.name", "postgresql")


# ─────────────────────────────────────────────────────────────
app = FastAPI(title="data-service", version=SERVICE_VERSION)

if OTEL_ENABLED:
    FastAPIInstrumentor.instrument_app(app, excluded_urls="healthz,metrics")

init_pool()


@app.get("/healthz")
def healthz():
    return {"status": "ok", "chaos_error_rate": CHAOS_ERROR_RATE}


@app.get("/inventory/{product_id}")
def consultar_inventario(product_id: str):
    """Consulta el inventario de un producto.

    Si CHAOS_ERROR_RATE es mayor que cero, una fraccion de las peticiones
    falla de forma deliberada. Esa inyeccion ocurre antes de tocar la base
    de datos, de modo que el fallo simula una degradacion del servicio y
    no una corrupcion de los datos.
    """
    t0 = time.time()

    # ── Inyeccion de fallo del Experimento 2 ──
    if CHAOS_ERROR_RATE > 0 and random.random() < CHAOS_ERROR_RATE:
        span = trace.get_current_span()
        span.set_attribute("chaos.experiment.active", True)
        span.set_attribute("chaos.fault.type", "error_injection")
        span.set_status(trace.Status(trace.StatusCode.ERROR, "Fallo inyectado"))
        db_queries.add(1, {"operation": "SELECT", "result": "error"})
        logger.error(f"Fallo inyectado por experimento de caos, producto {product_id}")
        raise HTTPException(status_code=500, detail="Error interno del servicio de datos")

    query = "SELECT product_id, name, stock, price FROM inventory WHERE product_id = %s"

    with tracer.start_as_current_span("consultar_inventario") as span:
        _span_db(span, "SELECT", "inventory", query)
        span.set_attribute("ecommerce.product.id", product_id)

        conn = db_pool.getconn()
        pool_usage.add(1)
        try:
            with conn.cursor() as cur:
                cur.execute(query, (product_id,))
                fila = cur.fetchone()
                span.set_attribute("db.response.returned_rows", 1 if fila else 0)
        finally:
            db_pool.putconn(conn)
            pool_usage.add(-1)

    ms = (time.time() - t0) * 1000
    db_duration.record(ms, {"operation": "SELECT", "table": "inventory"})

    if not fila:
        db_queries.add(1, {"operation": "SELECT", "result": "not_found"})
        raise HTTPException(status_code=404, detail="Producto no encontrado")

    db_queries.add(1, {"operation": "SELECT", "result": "success"})
    logger.info(f"Inventario consultado para {product_id} en {ms:.1f} ms")

    return {
        "product_id": fila[0], "name": fila[1],
        "stock": fila[2], "price": float(fila[3]),
        "query_duration_ms": round(ms, 1),
    }


@app.post("/inventory/{product_id}/reserve")
def reservar_stock(product_id: str, payload: dict):
    """Reserva unidades de inventario dentro de una transaccion."""
    cantidad = payload.get("quantity", 1)
    t0 = time.time()

    query = "UPDATE inventory SET stock = stock - %s WHERE product_id = %s AND stock >= %s"

    with tracer.start_as_current_span("reservar_stock") as span:
        _span_db(span, "UPDATE", "inventory", query)
        span.set_attribute("ecommerce.product.id", product_id)
        span.set_attribute("ecommerce.reserve.quantity", cantidad)

        conn = db_pool.getconn()
        pool_usage.add(1)
        try:
            with conn.cursor() as cur:
                cur.execute(query, (cantidad, product_id, cantidad))
                afectadas = cur.rowcount
                span.set_attribute("db.response.returned_rows", afectadas)

                if afectadas > 0:
                    ctx = trace.get_current_span().get_span_context()
                    cur.execute(
                        "INSERT INTO audit_log (operation, trace_id) VALUES (%s, %s)",
                        ("reserve", format(ctx.trace_id, "032x") if ctx.is_valid else None),
                    )
            conn.commit()
        except Exception:
            conn.rollback()
            raise
        finally:
            db_pool.putconn(conn)
            pool_usage.add(-1)

    ms = (time.time() - t0) * 1000
    db_duration.record(ms, {"operation": "UPDATE", "table": "inventory"})

    if afectadas == 0:
        db_queries.add(1, {"operation": "UPDATE", "result": "insufficient_stock"})
        logger.error(f"Stock insuficiente para {product_id}, solicitadas {cantidad}")
        raise HTTPException(status_code=409, detail="Stock insuficiente")

    db_queries.add(1, {"operation": "UPDATE", "result": "success"})
    logger.info(f"Reservadas {cantidad} unidades de {product_id} en {ms:.1f} ms")

    return {"product_id": product_id, "reserved": cantidad, "duration_ms": round(ms, 1)}


@app.get("/inventory")
def listar_inventario(limite: int = 10):
    """Listado paginado del inventario."""
    query = "SELECT product_id, name, stock FROM inventory ORDER BY product_id LIMIT %s"
    t0 = time.time()

    with tracer.start_as_current_span("listar_inventario") as span:
        _span_db(span, "SELECT", "inventory", query)
        conn = db_pool.getconn()
        try:
            with conn.cursor() as cur:
                cur.execute(query, (limite,))
                filas = cur.fetchall()
                span.set_attribute("db.response.returned_rows", len(filas))
        finally:
            db_pool.putconn(conn)

    ms = (time.time() - t0) * 1000
    db_duration.record(ms, {"operation": "SELECT", "table": "inventory"})
    db_queries.add(1, {"operation": "SELECT", "result": "success"})

    return {"items": [{"product_id": f[0], "name": f[1], "stock": f[2]} for f in filas]}
