"""
Modulo de seguridad — Golden Signals del Modulo C

Se importa desde service-a y agrega un endpoint de autenticacion que
emite las metricas necesarias para el dashboard de seguridad:
intentos fallidos, ratio de fallo y origen del trafico.

No pretende ser un sistema de autenticacion real. Su proposito es
generar senales de seguridad observables y medibles, del mismo modo
que el resto del laboratorio genera senales de negocio.
"""
import time
import hashlib
import logging

from fastapi import APIRouter, HTTPException, Request
from opentelemetry import trace, metrics

tracer = trace.get_tracer("security", "1.0.0")
meter = metrics.get_meter("security", "1.0.0")

logger = logging.getLogger("service-a")

# ── Metricas de los Golden Signals de seguridad ──
auth_attempts = meter.create_counter(
    "security.auth.attempts",
    unit="1",
    description="Intentos de autenticacion por resultado",
)
auth_duration = meter.create_histogram(
    "security.auth.duration",
    unit="ms",
    description="Latencia del proceso de autenticacion",
)

router = APIRouter()

# Credenciales de laboratorio. En un sistema real esto viviria en un
# gestor de secretos y las contrasenas estarian con salt por usuario.
_USUARIOS = {
    "admin":    hashlib.sha256(b"otel2026").hexdigest(),
    "operador": hashlib.sha256(b"lab2026").hexdigest(),
}


@router.post("/auth/login")
async def login(request: Request, payload: dict):
    """Autentica un usuario y emite las senales de seguridad del intento."""
    t0 = time.time()
    usuario = payload.get("username", "")
    clave = payload.get("password", "")
    origen = request.client.host if request.client else "desconocido"

    with tracer.start_as_current_span("autenticar_usuario") as span:
        # Atributos semanticos de identidad. Nunca se registra la clave.
        span.set_attribute("enduser.id", usuario)
        span.set_attribute("client.address", origen)
        span.set_attribute("security.auth.method", "password")

        hash_recibido = hashlib.sha256(clave.encode()).hexdigest()
        valido = _USUARIOS.get(usuario) == hash_recibido

        span.set_attribute("security.auth.result", "success" if valido else "failure")

        ms = (time.time() - t0) * 1000
        auth_duration.record(ms, {"result": "success" if valido else "failure"})

        if not valido:
            span.set_attribute("security.auth.failure_reason", "credenciales_invalidas")
            span.set_status(trace.Status(trace.StatusCode.ERROR, "Autenticacion fallida"))
            auth_attempts.add(1, {"result": "failure", "method": "password"})
            logger.error(f"Autenticacion fallida para el usuario {usuario} desde {origen}")
            raise HTTPException(status_code=401, detail="Credenciales invalidas")

        auth_attempts.add(1, {"result": "success", "method": "password"})
        logger.info(f"Autenticacion exitosa para el usuario {usuario}")

    return {
        "authenticated": True,
        "user": usuario,
        "duration_ms": round(ms, 1),
    }


@router.get("/auth/status")
def estado_seguridad():
    """Expone el estado del modulo, util para verificar que esta activo."""
    return {
        "modulo": "security-golden-signals",
        "metricas": [
            "security_auth_attempts_total",
            "security_auth_duration_milliseconds",
        ],
        "usuarios_configurados": len(_USUARIOS),
    }
