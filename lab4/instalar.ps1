# ===============================================================
#  INSTALACION DEL LABORATORIO INTEGRADOR
#  Modulos A (data-service), B (reglas AIOps) y C (seguridad)
# ===============================================================

$ErrorActionPreference = "Continue"

function Paso { param($n, $txt) Write-Host ""; Write-Host "[$n] $txt" -ForegroundColor Cyan }
function Ok   { param($txt) Write-Host "    OK  $txt" -ForegroundColor Green }
function Warn { param($txt) Write-Host "    !   $txt" -ForegroundColor Yellow }

Write-Host ""
Write-Host "===================================================" -ForegroundColor Yellow
Write-Host "  LABORATORIO INTEGRADOR - Instalacion" -ForegroundColor Yellow
Write-Host "===================================================" -ForegroundColor Yellow

# --- 1 . Verificaciones previas ---
Paso 1 "Verificando requisitos"

$dockerOk = $true
try { docker version --format "{{.Server.Version}}" | Out-Null } catch { $dockerOk = $false }
if (-not $dockerOk) { Write-Host "    Docker Desktop no esta corriendo" -ForegroundColor Red; exit 1 }
Ok "Docker responde"

if (-not (Test-Path "service-a\main.py")) {
    Write-Host "    No se encuentra service-a. Ejecuta desde la raiz del repo." -ForegroundColor Red
    exit 1
}
Ok "Estructura del laboratorio anterior encontrada"

if (-not (Test-Path "data-service\main.py")) {
    Write-Host "    Falta data-service. Revisa que copiaste el contenido del ZIP." -ForegroundColor Red
    exit 1
}
Ok "data-service presente"

# --- 2 . Integrar el modulo de seguridad en service-a ---
Paso 2 "Integrando el modulo de seguridad en service-a"

Copy-Item "security\security_module.py" "service-a\security_module.py" -Force

$mainA = Get-Content "service-a\main.py" -Raw

if ($mainA -notmatch "security_module") {
    $lineas = @(
        "",
        "",
        "# Modulo C - Golden Signals de Seguridad",
        "from security_module import router as security_router",
        "app.include_router(security_router)",
        "logger.info('Modulo de seguridad registrado')"
    )
    Add-Content -Path "service-a\main.py" -Value $lineas -Encoding UTF8
    Ok "Router de seguridad agregado a service-a"
} else {
    Warn "El modulo de seguridad ya estaba integrado"
}

# --- 3 . Levantar el stack completo ---
Paso 3 "Levantando los 8 contenedores"

docker compose up -d --build
Ok "Comando de arranque ejecutado"

Write-Host "    Esperando a que PostgreSQL acepte conexiones..." -ForegroundColor Gray
Start-Sleep -Seconds 45

# --- 4 . Verificar cada componente ---
Paso 4 "Verificando componentes"

$servicios = @(
    @{ n = "service-a";    u = "http://localhost:8001/healthz" }
    @{ n = "service-b";    u = "http://localhost:8002/healthz" }
    @{ n = "data-service"; u = "http://localhost:8003/healthz" }
    @{ n = "Prometheus";   u = "http://localhost:9090/-/healthy" }
    @{ n = "Jaeger";       u = "http://localhost:16686/" }
    @{ n = "Grafana";      u = "http://localhost:3001/api/health" }
)

foreach ($s in $servicios) {
    $nombre = $s.n
    $url = $s.u
    $vivo = $true
    try { Invoke-WebRequest -Uri $url -TimeoutSec 5 -UseBasicParsing | Out-Null } catch { $vivo = $false }
    if ($vivo) { Ok "$nombre responde" } else { Warn "$nombre aun no responde" }
}

# --- 5 . Confirmar que las reglas AIOps se cargaron ---
Paso 5 "Verificando las reglas de alerta"

Start-Sleep -Seconds 10

$reglasOk = $true
try { $r = Invoke-RestMethod -Uri "http://localhost:9090/api/v1/rules" -TimeoutSec 10 } catch { $reglasOk = $false }

if ($reglasOk) {
    $grupos = @($r.data.groups).Count
    if ($grupos -gt 0) {
        $totalReglas = 0
        foreach ($g in $r.data.groups) { $totalReglas += @($g.rules).Count }
        Ok "$grupos grupos con $totalReglas reglas cargadas"
        foreach ($g in $r.data.groups) { Write-Host "        - $($g.name)" -ForegroundColor Gray }
    } else {
        Warn "Prometheus no cargo ninguna regla. Revisa monitoring\alert-rules.yml"
    }
} else {
    Warn "No fue posible consultar la API de reglas"
}

# --- 6 . Generar trafico inicial ---
Paso 6 "Generando trafico para poblar el baseline"

Write-Host "    120 peticiones sobre los tres servicios..." -ForegroundColor Gray
for ($i = 1; $i -le 40; $i++) {
    curl.exe -s -o NUL -X POST http://localhost:8001/checkout
    $num = Get-Random -Minimum 1 -Maximum 20
    $id = "prod-" + $num.ToString("000")
    curl.exe -s -o NUL "http://localhost:8003/inventory/$id"
    curl.exe -s -o NUL "http://localhost:8003/inventory"
}
Ok "Trafico generado"

# --- 7 . Generar senales de seguridad ---
Paso 7 "Generando senales de seguridad"

$bodyOk  = '{"username":"admin","password":"otel2026"}'
$bodyMal = '{"username":"admin","password":"incorrecta"}'
$headers = @{ "Content-Type" = "application/json" }

$exitos = 0
for ($i = 1; $i -le 15; $i++) {
    try {
        Invoke-RestMethod -Uri "http://localhost:8001/auth/login" -Method Post -Headers $headers -Body $bodyOk -TimeoutSec 5 | Out-Null
        $exitos++
    } catch { }
}

$fallos = 0
for ($i = 1; $i -le 8; $i++) {
    try {
        Invoke-RestMethod -Uri "http://localhost:8001/auth/login" -Method Post -Headers $headers -Body $bodyMal -TimeoutSec 5 | Out-Null
    } catch { $fallos++ }
}

Ok "$exitos autenticaciones exitosas y $fallos fallidas registradas"

# --- Resumen ---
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
Write-Host "  Siguiente paso - ejecutar el Modulo D:" -ForegroundColor Cyan
Write-Host "    .\chaos\ejecutar-experimentos.ps1" -ForegroundColor White
Write-Host ""
