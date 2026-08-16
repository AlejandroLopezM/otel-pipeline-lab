// ═══════════════════════════════════════════════════════════════
// Benchmark de overhead de OpenTelemetry
//
// Se ejecuta dos veces contra el mismo codigo:
//   1. OTEL_ENABLED=false  → linea base
//   2. OTEL_ENABLED=true   → con instrumentacion
//
// Carga: rampeo hasta 100 usuarios concurrentes, 5 minutos.
// Mantener la carga sostenida es lo que obliga al sistema a
// mostrar su comportamiento real, no un pico instantaneo.
// ═══════════════════════════════════════════════════════════════

import http from 'k6/http';
import { check, sleep } from 'k6';
import { Trend, Rate } from 'k6/metrics';

const checkoutLatency = new Trend('checkout_latency_ms');
const errorRate = new Rate('errores');

export const options = {
  stages: [
    { duration: '30s', target: 50 },   // rampeo inicial
    { duration: '60s', target: 50 },   // estabilizacion
    { duration: '30s', target: 100 },  // subida a carga plena
    { duration: '150s', target: 100 }, // carga sostenida — aqui esta el dato
    { duration: '30s', target: 0 },    // bajada
  ],
  thresholds: {
    http_req_duration: ['p(95)<500', 'p(99)<1000'],
    errores: ['rate<0.10'],
  },
};

const BASE_URL = __ENV.BASE_URL || 'http://localhost:8001';

export default function () {
  // 70 % checkout (flujo pesado, atraviesa los dos servicios y la BD)
  // 30 % consulta (flujo liviano)
  const esCheckout = Math.random() < 0.7;

  let res;
  if (esCheckout) {
    res = http.post(`${BASE_URL}/checkout`, null, {
      headers: { 'Content-Type': 'application/json' },
      tags: { endpoint: 'checkout' },
    });
    checkoutLatency.add(res.timings.duration);
  } else {
    res = http.get(`${BASE_URL}/orders`, { tags: { endpoint: 'orders' } });
  }

  // El 402 es un rechazo legitimo de negocio, no un fallo del sistema.
  // Contarlo como error inflaria artificialmente la tasa.
  const ok = res.status === 200 || res.status === 402;
  check(res, { 'respuesta valida': () => ok });
  errorRate.add(!ok);

  sleep(Math.random() * 0.3);
}

export function handleSummary(data) {
  const escenario = __ENV.OTEL_LABEL || 'sin-etiqueta';
  const m = data.metrics;

  const resumen = {
    escenario,
    peticiones_totales: m.http_reqs?.values?.count ?? 0,
    rps_promedio: (m.http_reqs?.values?.rate ?? 0).toFixed(2),
    latencia_p50_ms: (m.http_req_duration?.values?.med ?? 0).toFixed(2),
    latencia_p95_ms: (m.http_req_duration?.values?.['p(95)'] ?? 0).toFixed(2),
    latencia_p99_ms: (m.http_req_duration?.values?.['p(99)'] ?? 0).toFixed(2),
    latencia_max_ms: (m.http_req_duration?.values?.max ?? 0).toFixed(2),
    tasa_error: ((m.errores?.values?.rate ?? 0) * 100).toFixed(2) + '%',
  };

  console.log('\n═══════════════════════════════════════');
  console.log(`  RESULTADO — ${escenario}`);
  console.log('═══════════════════════════════════════');
  Object.entries(resumen).forEach(([k, v]) => console.log(`  ${k.padEnd(22)} ${v}`));
  console.log('═══════════════════════════════════════\n');

  return {
    [`resultados/${escenario}.json`]: JSON.stringify(resumen, null, 2),
    stdout: '',
  };
}
