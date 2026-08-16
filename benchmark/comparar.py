#!/usr/bin/env python3
"""
Compara los dos escenarios del benchmark y calcula el overhead.
Genera la tabla en Markdown lista para pegar en el reporte tecnico.

Uso:  python3 benchmark/comparar.py
"""
import json
import os
import sys

BASE = os.path.join(os.path.dirname(__file__), "resultados")


def cargar(nombre):
    ruta = os.path.join(BASE, f"{nombre}.json")
    if not os.path.exists(ruta):
        print(f"Falta el archivo {ruta}")
        print("Ejecuta primero: bash benchmark/run-benchmark.sh")
        sys.exit(1)
    with open(ruta, encoding="utf-8") as f:
        return json.load(f)


def overhead(base, otel):
    """Calcula el sobrecosto porcentual respecto a la linea base."""
    b, o = float(base), float(otel)
    if b == 0:
        return 0.0
    return ((o - b) / b) * 100


def main():
    sin = cargar("sin-instrumentacion")
    con = cargar("con-instrumentacion")

    filas = [
        ("Latencia p50", "latencia_p50_ms", "ms"),
        ("Latencia p95", "latencia_p95_ms", "ms"),
        ("Latencia p99", "latencia_p99_ms", "ms"),
        ("Throughput", "rps_promedio", "req/s"),
        ("Peticiones totales", "peticiones_totales", ""),
    ]

    print("\n" + "=" * 78)
    print("  BENCHMARK DE OVERHEAD — OpenTelemetry")
    print("=" * 78)
    print(f"{'Metrica':<22}{'Sin OTel':>14}{'Con OTel':>14}{'Overhead':>14}")
    print("-" * 78)

    md = ["| Metrica | Sin instrumentacion | Con OTel | Overhead |",
          "|---|---|---|---|"]

    for etiqueta, clave, unidad in filas:
        b, o = sin[clave], con[clave]
        pct = overhead(b, o)
        signo = "+" if pct >= 0 else ""
        print(f"{etiqueta:<22}{str(b)+' '+unidad:>14}{str(o)+' '+unidad:>14}{signo+f'{pct:.1f}%':>14}")
        md.append(f"| {etiqueta} | {b} {unidad} | {o} {unidad} | {signo}{pct:.1f} % |")

    print("-" * 78)
    print(f"{'Tasa de error':<22}{sin['tasa_error']:>14}{con['tasa_error']:>14}")
    print("=" * 78)

    md.append(f"| Tasa de error | {sin['tasa_error']} | {con['tasa_error']} | — |")

    # Guardar la tabla lista para el reporte
    salida = os.path.join(BASE, "tabla-overhead.md")
    with open(salida, "w", encoding="utf-8") as f:
        f.write("# Resultados del benchmark de overhead\n\n")
        f.write("Carga: rampeo hasta 100 usuarios concurrentes, 5 minutos sostenidos.\n\n")
        f.write("\n".join(md))
        f.write("\n\n## Lectura\n\n")
        p95 = overhead(sin["latencia_p95_ms"], con["latencia_p95_ms"])
        f.write(f"El overhead observado en el percentil 95 es de {p95:.1f} %, ")
        f.write("medido con batching activo (1024 spans cada 5 s) y sin sampling. ")
        f.write("La literatura reporta rangos del 7 % al 42 % en configuraciones sin optimizar ")
        f.write("y del 3,4 % al 3,6 % con batching y sampling aplicados.\n")

    print(f"\nTabla en Markdown guardada en {salida}\n")

    # Recursos, si estan disponibles
    for escenario, archivo in [("SIN OTel", "recursos-sin-otel.txt"),
                               ("CON OTel", "recursos-con-otel.txt")]:
        ruta = os.path.join(BASE, archivo)
        if os.path.exists(ruta):
            print(f"--- Recursos {escenario} ---")
            with open(ruta, encoding="utf-8") as f:
                print(f.read())


if __name__ == "__main__":
    main()
