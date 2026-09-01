# ═══════════════════════════════════════════════════════════════
#  INSTALACION DEL LABORATORIO INTEGRADOR
#
#  Integra el Modulo A (tercer microservicio), el Modulo B (reglas
#  AIOps) y el Modulo C (Golden Signals de seguridad) sobre el
#  laboratorio existente, y verifica que todo quede operativo.
# ═══════════════════════════════════════════════════════════════

$ErrorActionPreference = "Stop"

function Paso { param($n, $txt) Write-Host "`n[$n] $txt" -ForegroundColor Cyan }
function Ok   { param($txt) Write-Host "    OK  $txt" -ForegroundColor Green }
function Warn { param($txt) Write-Host "    !   $txt" -ForegroundColor Yellow }

Write-Host ""
Write-Host "===================================================" -ForegroundColor Yellow
Write-Host "  LABORATORIO INTEGRADOR — Instalacion" -ForegroundColor Yellow
Write-Host "===================================================" -ForegroundColor Yellow

# ── 1 · Verificaciones previas ─────────────────────────────────
Paso 1 "Verificando requisitos"

try { docker version --format '{{.Server.Version}}' | Out-Null; Ok "Docker responde" }
catch { Write-Host "    Docker Desktop no esta corriendo" -ForegroundColor Red; exit 1 }

if (-not (Test-Path "service-a\main.py")) {
    Write-Host "    No se encuentra service-a. Ejecuta este script desde la raiz del repo." -ForegroundColor Red
    exit 1
}
Ok "Estructura del laboratorio anterior encontrada"

# ── 2 · Integrar el modulo de seguridad en service-a ───────────
Paso 2 "Integrando el modulo de seguridad en service-a"

Copy-Item "security\security_module.py" "service-a\security_module.py" -Force

$mainA = Get-Content "service-a\main.py" -Raw

if ($mainA -notmatch "security_module") {
    # Agrega el import y el registro del router al final del archivo
    $mainA += @"


# ═══════════════════════════════════════════════
# Modulo C — Golden Signals de Seguridad
# ═══════════════════════════════════════════════
from security_module import router as security_router
app.include_router(security_router)
logger.info("Modulo de seguridad registrado")
"@
    Set-Content "service-a\main.py" -Value $mainA -Encoding UTF8
    Ok "Router de seguridad agregado a service-a"
} else {
    Warn "El modulo de seguridad ya estaba integrado"
}

# ── 3 · Levantar el stack completo ─────────────────────────────
Paso 3 "Levantando los 8 contenedores"

docker compose up -d --build
Ok "Comando de arranque ejecutado"

Write-Host "    Esperando a que PostgreSQL acepte conexiones..." -ForegroundColor Gray
Start-Sleep -Seconds 40

# ── 4 · Verificar cada componente ──────────────────────────────
Paso 4 "Verificando componentes"

$servicios = @(
    @{ n = "service-a";    u = "http://localhost:8001/healthz" },
    @{ n = "service-b";    u = "http://localhost:8002/healthz" },
    @{ n = "data-service"; u = "http://localhost:8003/healthz" },
    @{ n = "Prometheus";   u = "http://localhost:9090/-/healthy" },
    @{ n = "Jaeger";       u = "http://localhost:16686/" },
    @{ n = "Grafana";      u = "http://localhost:3001/api/health" }
)

foreach ($s in $servicios) {
    try {
        Invoke-WebRequest -Uri $s.u -TimeoutSec 5 -UseBasicParsing | Out-Null
        Ok "$($s.n) responde"
    } catch {
        Warn "$($s.n) aun no responde — puede necesitar mas tiempo"
    }
}

# ── 5 · Confirmar que las reglas AIOps se cargaron ─────────────
Paso 5 "Verificando las reglas de alerta"

Start-Sleep -Seconds 10
try {
    $r = Invoke-RestMethod -Uri "http://localhost:9090/api/v1/rules" -TimeoutSec 10
    $grupos = $r.data.groups.Count
    $reglas = ($r.data.groups | ForEach-Object { $_.rules }).Count

    if ($grupos -gt 0) {
        Ok "$grupos grupos con $reglas reglas cargadas"
        foreach ($g in $r.data.groups) {
            Write-Host "        - $($g.name)" -ForegroundColor Gray
        }
    } else {
        Warn "Prometheus no cargo ninguna regla. Revisa monitoring\alert-rules.yml"
    }
} catch {
    Warn "No fue posible consultar la API de reglas"
}

# ── 6 · Generar trafico inicial ────────────────────────────────
Paso 6 "Generando trafico para poblar el baseline"

Write-Host "    120 peticiones sobre los tres servicios..." -ForegroundColor Gray
for ($i = 1; $i -le 40; $i++) {
    curl.exe -s -o NUL -X POST http://localhost:8001/checkout
    $id = '{0:d3}' -f (Get-Random -Min 1 -Max 20)
    curl.exe -s -o NUL "http://localhost:8003/inventory/prod-$id"
    curl.exe -s -o NUL "http://localhost:8003/inventory"
}
Ok "Trafico generado"

# ── 7 · Generar senales de seguridad ───────────────────────────
Paso 7 "Generando senales de seguridad"

# Autenticaciones correctas
for ($i = 1; $i -le 15; $i++) {
    curl.exe -s -o NUL -X POST http://localhost:8001/auth/login `
        -H "Content-Type: application/json" `
        -d '{\"username\":\"admin\",\"password\":\"otel2026\"}'
}
# Autenticaciones fallidas — alimentan el panel de fuerza bruta
for ($i = 1; $i -le 8; $i++) {
    curl.exe -s -o NUL -X POST http://localhost:8001/auth/login `
        -H "Content-Type: application/json" `
        -d '{\"username\":\"admin\",\"password\":\"incorrecta\"}'
}
Ok "15 autenticaciones exitosas y 8 fallidas registradas"

# ── Resumen ────────────────────────────────────────────────────
Write-Host ""
Write-Host "===================================================" -ForegroundColor Yellow
Write-Host "  INSTALACION COMPLETA" -ForegroundColor Yellow
Write-Host "===================================================" -ForegroundColor Yellow
Write-Host ""
Write-Host "  Interfaces disponibles:" -ForegroundColor Cyan
Write-Host "    Grafana      http://localhost:3001    (admin / otel2026)"
Write-Host "    Prometheus   http://localhost:9090"
Write-Host "    Jaeger       http://localhost:16686"
Write-Host "    data-service http://localhost:8003/docs"
Write-Host ""
Write-Host "  Siguiente paso — ejecutar el Modulo D:" -ForegroundColor Cyan
Write-Host "    .\chaos\ejecutar-experimentos.ps1" -ForegroundColor White
Write-Host ""
