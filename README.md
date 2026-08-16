# LAB: Pipeline OpenTelemetry End-to-End con Jaeger y Prometheus

Laboratorio de la Unidad 2 del curso de Observabilidad en Ambientes Productivos, Maestría en Arquitectura de Software, Universidad de La Sabana.

Implementa un pipeline de observabilidad completo sobre dos microservicios instrumentados con OpenTelemetry, emitiendo los tres pilares y con correlación cross-signal a través del `trace_id`.

---

## Arquitectura

```
service-a (gateway)          service-b (pagos)
   FastAPI + OTel SDK   ──►    FastAPI + OTel SDK + SQLite
        │                            │
        └──────── OTLP gRPC :4317 ───┘
                       │
                       ▼
              ┌─────────────────┐
              │  OTel Collector │
              │                 │
              │  RECEIVERS      │  otlp · prometheus · hostmetrics
              │  PROCESSORS     │  memory_limiter → resource →
              │                 │  resourcedetection → filter/health → batch
              │  CONNECTOR      │  spanmetrics (métricas RED sin muestrear)
              │  EXPORTERS      │  jaeger · prometheus · loki
              └─────────────────┘
                       │
        ┌──────────────┼──────────────┐
        ▼              ▼              ▼
     Jaeger       Prometheus         Loki
     trazas        métricas          logs
        └──────────────┴──────────────┘
                       │
                    Grafana
          correlación por trace_id
```

---

## Cómo levantarlo

Requisito: Docker Desktop corriendo.

```bash
docker compose up -d --build
```

Espera unos 30 segundos y verifica que los siete contenedores estén arriba:

```bash
docker compose ps
```

### Generar tráfico

```bash
# Una petición de checkout
curl -X POST http://localhost:8001/checkout

# Tráfico continuo para poblar los dashboards
for i in $(seq 1 100); do curl -s -X POST http://localhost:8001/checkout > /dev/null; done
```

---

## URLs

| Servicio | URL | Credenciales |
|---|---|---|
| service-a | http://localhost:8001/docs | — |
| service-b | http://localhost:8002/docs | — |
| Jaeger UI | http://localhost:16686 | — |
| Prometheus | http://localhost:9090 | — |
| Grafana | http://localhost:3001 | admin / otel2026 |
| Collector zpages | http://localhost:55679/debug/tracez | — |
| Collector health | http://localhost:13133 | — |
| Collector métricas | http://localhost:8888/metrics | — |

---

## Verificar la correlación cross-signal

Este es el punto central del laboratorio: comprobar que el mismo `trace_id` aparece en las tres señales.

**1. Genera una petición y captura el trace_id del log:**

```bash
curl -X POST http://localhost:8001/checkout
docker compose logs service-a --tail 5
```

En la salida verás una línea JSON como esta:

```json
{"timestamp":"2026-08-16T22:53:56","severity":"INFO","service.name":"service-a",
 "message":"Checkout completado en 48.3 ms",
 "trace_id":"3b3b61fd6b1f0e8cd4a9272c0a92d435","span_id":"d4b771f338dbbec5"}
```

**2. Busca ese trace_id en Jaeger:**

Abre http://localhost:16686, pega el `trace_id` en el buscador y verás la traza completa con los spans de ambos servicios, incluida la llamada a la base de datos.

**3. Salta desde el log a la traza en Grafana:**

En Grafana → Explore → datasource Loki, busca `{service_name="service-a"}`. Al expandir una línea de log aparece el botón **TraceID** que lleva directamente a la traza en Jaeger. Esa correlación está configurada en `grafana/provisioning/datasources/datasources.yml` mediante `derivedFields`.

---

## Benchmark de overhead

Compara la misma carga con y sin instrumentación:

```bash
bash benchmark/run-benchmark.sh
python3 benchmark/comparar.py
```

El script ejecuta k6 con rampeo hasta 100 usuarios concurrentes durante 5 minutos en cada escenario, y genera la tabla comparativa en `benchmark/resultados/tabla-overhead.md`.

La variable `OTEL_ENABLED` permite apagar toda la instrumentación sin tocar el código, que es lo que hace posible la comparación contra una línea base real.

---

## Estructura del repositorio

```
otel-lab/
├── service-a/                  gateway de órdenes
│   ├── main.py                 instrumentación auto + custom spans
│   ├── requirements.txt
│   └── Dockerfile              multistage, usuario no-root
├── service-b/                  procesador de pagos
│   ├── main.py                 recibe contexto W3C propagado
│   ├── requirements.txt
│   └── Dockerfile
├── collector/
│   ├── otel-collector-config.yaml
│   └── prometheus.yml
├── grafana/
│   ├── provisioning/           datasources con correlación
│   └── dashboards/             9 paneles, incluye 4 SLIs
├── benchmark/
│   ├── load-test.js            script k6
│   ├── run-benchmark.sh        automatiza los dos escenarios
│   └── comparar.py             calcula el overhead
├── terraform/
│   ├── gcp/                    Cloud Run + sidecar del Collector
│   └── aws/                    ECS Fargate + sidecar
├── k8s/                        DaemonSet del Collector
├── docker-compose.yml
└── README.md
```

---

## Decisiones de diseño

**El `memory_limiter` va primero en la cadena de processors.** Un colector caído es invisible: no genera alerta y se pierde el 100 % de la telemetría. Rechazar de forma controlada devuelve error al SDK, que reintenta después.

**El connector `spanmetrics` se alimenta del flujo completo de spans.** Las métricas RED que sostienen los SLIs se derivan antes de cualquier muestreo, porque calcular un SLI sobre trazas muestreadas con retención total de errores produce un sesgo enorme.

**Los health checks se filtran.** Kubernetes golpea `/healthz` constantemente contra cada réplica y esos spans son almacenamiento sin valor diagnóstico.

**La instrumentación se reparte.** Lo automático cubre las fronteras técnicas (HTTP entrante y saliente, SQLite), donde el vocabulario ya está estandarizado. Lo manual se reserva para los eventos de negocio bajo el namespace `ecommerce.*`, que ninguna librería puede inferir.

**El puerto 4318 está expuesto aunque hoy no se use.** Es el único protocolo que entiende un navegador, así que es la puerta de entrada para instrumentar el frontend más adelante.

---

## Atributos semánticos

Se siguen las OTel Semantic Conventions v1.x, con un namespace propio para los eventos de negocio.

| Ámbito | Atributos |
|---|---|
| Resource | `service.name`, `service.version`, `service.namespace`, `deployment.environment.name`, `cloud.provider`, `cloud.region` |
| HTTP | `http.request.method`, `http.response.status_code`, `http.route` |
| Base de datos | `db.system.name`, `db.operation.name`, `db.collection.name` |
| Negocio | `ecommerce.cart.value`, `ecommerce.checkout.step`, `ecommerce.payment.method`, `ecommerce.payment.status`, `ecommerce.payment.declined_reason` |

---

## Despliegue en nube

Los manifiestos de Terraform despliegan la misma aplicación en ambas nubes con el Collector como sidecar:

```bash
# GCP — Cloud Run
cd terraform/gcp && terraform init && terraform apply -var="project_id=TU_PROYECTO"

# AWS — ECS Fargate
cd terraform/aws && terraform init && terraform apply -var="ecr_repository=TU_ECR"
```

Los exporters de `googlecloud` y `awsxray` están declarados en `collector/otel-collector-config.yaml` y se activan descomentándolos en el pipeline correspondiente.

---

## Autor

Alejandro Miguel López Castañeda — Universidad de La Sabana, agosto de 2026.
