# Laboratorio integrador — Sistema de observabilidad end-to-end

Actividad 3.3 · Observabilidad en Ambientes Productivos · Universidad de La Sabana

Extiende el laboratorio de la Actividad 2.2 hacia un sistema observable de nivel producción, integrando los cinco módulos de la rúbrica.

---

## Instalación

Ejecutar desde la raíz del repositorio, con Docker Desktop corriendo:

```powershell
.\instalar.ps1
```

El script integra el módulo de seguridad en `service-a`, levanta los ocho contenedores, verifica que las reglas de alerta se hayan cargado y genera el tráfico inicial que alimenta el baseline.

---

## Módulo A — Arquitectura observable completa

Tres microservicios instrumentados con OTel SDK y los tres pilares.

```
service-a :8001  ──►  service-b :8002  ──►  SQLite
     │
     └──────────►  data-service :8003  ──►  PostgreSQL
                          │
                    OTel Collector :4317
                          │
        ┌─────────────────┼─────────────────┐
     Jaeger          Prometheus            Loki
        └─────────────────┴─────────────────┘
                       Grafana
```

El `data-service` implementa las **OTel Database Semantic Conventions v1.x**:

| Atributo | Valor |
|---|---|
| `db.system.name` | `postgresql` |
| `db.namespace` | `ecommerce` |
| `db.operation.name` | `SELECT`, `UPDATE`, `INSERT` |
| `db.collection.name` | `inventory`, `audit_log` |
| `db.query.text` | consulta parametrizada, sin valores reales |
| `db.response.returned_rows` | filas devueltas o afectadas |

La consulta se registra siempre parametrizada para no filtrar datos personales hacia la telemetría.

**Service mesh:** codificado en Terraform (Cloud Service Mesh para GCP, App Mesh para AWS) pero no desplegado. Ver la sección de limitaciones.

---

## Módulo B — Detección automática de anomalías

La regla central correlaciona dos condiciones que deben cumplirse **simultáneamente**:

```promql
svc:error_rate:current > svc:error_rate:umbral_dinamico
  AND
svc:latency_p99:current > 250
```

Donde el umbral dinámico se calcula como:

```promql
umbral = baseline_1h + (2 × stddev_1h)
```

Un pico de errores sin impacto en latencia puede ser un escáner automatizado; un pico de latencia sin errores puede ser una campaña de marketing. Los dos a la vez sí describen un problema.

### Grupo de control

El archivo `monitoring/alert-rules.yml` define además dos reglas con **umbral estático fijo** que evalúan los mismos datos. No están pensadas para operar, sino para medir cuántas alertas produciría cada enfoque sobre el mismo tráfico. La comparación se visualiza en el panel *Comparativa de detección* del dashboard de AIOps.

---

## Módulo C — Observabilidad de red y seguridad

Golden Signals implementados en `security/security_module.py`:

| Señal | Métrica | Qué detecta |
|---|---|---|
| Autenticaciones fallidas | `security_auth_attempts_total{result="failure"}` | Fuerza bruta |
| Ratio de fallo | `security:auth_failure_ratio` | Proporción sobre el total |
| Tráfico Norte-Sur | `network:traffic_north_south:rate` | Peticiones externas |
| Tráfico Este-Oeste | `network:traffic_east_west:rate` | Comunicación entre servicios |
| Latencia de autenticación | `security_auth_duration_milliseconds` | Canal lateral por temporización |

Dos alertas asociadas: `PosibleFuerzaBruta` y `TraficoEsteOesteAnomalo`.

**VPC Flow Logs y Security Command Center:** codificados en Terraform con filtros de métrica y alarmas de detección de anomalías, no desplegados.

---

## Módulo D — Chaos Engineering

```powershell
.\chaos\ejecutar-experimentos.ps1
```

| | Experimento 1 | Experimento 2 |
|---|---|---|
| Objetivo | `service-b` | `data-service` |
| Fallo | Latencia +200 ms | Tasa de error 10 % |
| Herramienta | `tc netem` (kernel) | `CHAOS_ERROR_RATE` |
| Blast radius | 1 de 8 contenedores | 1 de 8 contenedores |
| Rollback | `tc qdisc del` | Recreación del contenedor |
| MTTD objetivo | < 120 s | < 120 s |

El MTTD se mide consultando `/api/v1/alerts` cada cinco segundos hasta que alguna alerta pasa a estado `firing`. Con `scrape_interval` de 10 s, `evaluation_interval` de 10 s y `for: 30s`, el tiempo teórico de detección queda entre 40 y 55 segundos.

---

## Módulo E — Madurez de observabilidad

La autoevaluación contra los ocho dominios del Observability Foundation Blueprint y el roadmap a tres meses están en el reporte ejecutivo, en `docs/`.

---

## Limitaciones declaradas

Conviene ser explícito sobre qué se ejecutó y qué quedó codificado:

**Ejecutado y verificado localmente:** los tres microservicios con instrumentación completa, las reglas AIOps con su grupo de control, los Golden Signals de seguridad, los dos experimentos de caos con MTTD medido y los dos dashboards.

**Codificado y versionado, no desplegado:** Cloud SQL, RDS, Cloud Service Mesh, App Mesh, VPC Flow Logs, Security Command Center, Security Hub y DevOps Guru. El Terraform está completo en `terraform/gcp/` y `terraform/aws/`, pero requiere credenciales de nube que no estuvieron disponibles.

Los exportadores de `googlecloud` y `awsxray` están declarados en la configuración del Collector y se activan descomentándolos en el pipeline correspondiente.

---

## URLs

| Servicio | URL | Credenciales |
|---|---|---|
| Grafana | http://localhost:3001 | admin / otel2026 |
| Prometheus | http://localhost:9090 | — |
| Jaeger | http://localhost:16686 | — |
| data-service | http://localhost:8003/docs | — |
