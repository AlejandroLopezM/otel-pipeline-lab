#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════
# Benchmark comparativo de overhead de OpenTelemetry
#
# Ejecuta la misma carga dos veces sobre el mismo codigo:
#   escenario A → OTEL_ENABLED=false  (linea base)
#   escenario B → OTEL_ENABLED=true   (instrumentado)
#
# Uso:  bash benchmark/run-benchmark.sh
# ═══════════════════════════════════════════════════════════════
set -e

cd "$(dirname "$0")/.."
mkdir -p benchmark/resultados

echo ""
echo "═══════════════════════════════════════════════════"
echo "  ESCENARIO A — SIN instrumentacion (linea base)"
echo "═══════════════════════════════════════════════════"

OTEL_ENABLED=false docker compose up -d --build service-a service-b
echo "Esperando 20s a que los servicios esten listos..."
sleep 20

# Medir recursos antes de la carga
docker stats --no-stream --format "{{.Name}};{{.CPUPerc}};{{.MemUsage}}" \
  service-a service-b > benchmark/resultados/recursos-sin-otel.txt

docker run --rm --network host \
  -v "$PWD/benchmark:/scripts" \
  -e BASE_URL=http://localhost:8001 \
  -e OTEL_LABEL=sin-instrumentacion \
  grafana/k6:latest run /scripts/load-test.js || true

# Capturar el pico de recursos
docker stats --no-stream --format "{{.Name}};{{.CPUPerc}};{{.MemUsage}}" \
  service-a service-b >> benchmark/resultados/recursos-sin-otel.txt

echo ""
echo "═══════════════════════════════════════════════════"
echo "  ESCENARIO B — CON instrumentacion OTel"
echo "═══════════════════════════════════════════════════"

OTEL_ENABLED=true docker compose up -d --build
echo "Esperando 25s a que el pipeline completo este listo..."
sleep 25

docker stats --no-stream --format "{{.Name}};{{.CPUPerc}};{{.MemUsage}}" \
  service-a service-b otel-collector > benchmark/resultados/recursos-con-otel.txt

docker run --rm --network host \
  -v "$PWD/benchmark:/scripts" \
  -e BASE_URL=http://localhost:8001 \
  -e OTEL_LABEL=con-instrumentacion \
  grafana/k6:latest run /scripts/load-test.js || true

docker stats --no-stream --format "{{.Name}};{{.CPUPerc}};{{.MemUsage}}" \
  service-a service-b otel-collector >> benchmark/resultados/recursos-con-otel.txt

echo ""
echo "═══════════════════════════════════════════════════"
echo "  Resultados en benchmark/resultados/"
echo "═══════════════════════════════════════════════════"
ls -la benchmark/resultados/
echo ""
echo "Ahora ejecuta:  python3 benchmark/comparar.py"
