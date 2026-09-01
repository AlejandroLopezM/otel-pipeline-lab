# ===============================================================
#  MODULO D - Chaos Engineering controlado
#
#  Experimento 1 . Latencia de 200 ms en service-b  (tc netem)
#  Experimento 2 . Tasa de error del 10 % en data-service
#
#  Objetivo de ambos: MTTD por debajo de 120 segundos.
#  El MTTD se mide consultando la API de Prometheus cada 5 segundos
#  hasta que alguna alerta pasa a estado firing.
# ===============================================================

$ErrorActionPreference = "Continue"
$OUT = "docs\integrador"
New-Item -ItemType Directory -Force -Path $OUT | Out-Null

$PROM = "http://localhost:9090"

# -------------------------------------------------------------
function Get-AlertasActivas {
    try {
        $r = Invoke-RestMethod -Uri "$PROM/api/v1/alerts" -TimeoutSec 5
        return @($r.data.alerts | Where-Object { $_.state -eq "firing" })
    } catch { return @() }
}

function Medir-MTTD {
    param([int]$TimeoutSeg = 180, [string]$Experimento)

    $t0 = Get-Date
    Write-Host "   Esperando deteccion..." -ForegroundColor Gray

    while (((Get-Date) - $t0).TotalSeconds -lt $TimeoutSeg) {
        $alertas = Get-AlertasActivas
        if ($alertas.Count -gt 0) {
            $mttd = [math]::Round(((Get-Date) - $t0).TotalSeconds, 1)
            Write-Host ""
            Write-Host "   ALERTA DETECTADA - MTTD = $mttd segundos" -ForegroundColor Green
            foreach ($a in $alertas) {
                Write-Host "     . $($a.labels.alertname)  [$($a.labels.severity)]" -ForegroundColor Yellow
            }
            return [PSCustomObject]@{
                experimento = $Experimento
                mttd_segundos = $mttd
                objetivo_cumplido = ($mttd -le 120)
                alertas = @($alertas | ForEach-Object { $_.labels.alertname })
                total_alertas = $alertas.Count
                timestamp = (Get-Date -Format "yyyy-MM-dd HH:mm:ss")
            }
        }
        Start-Sleep -Seconds 5
        Write-Host "." -NoNewline -ForegroundColor DarkGray
    }

    Write-Host ""
    Write-Host "   No se detecto alerta en $TimeoutSeg segundos" -ForegroundColor Red
    return [PSCustomObject]@{
        experimento = $Experimento
        mttd_segundos = $null
        objetivo_cumplido = $false
        alertas = @()
        total_alertas = 0
        timestamp = (Get-Date -Format "yyyy-MM-dd HH:mm:ss")
    }
}

function Generar-Trafico {
    param([int]$Segundos = 60)
    $fin = (Get-Date).AddSeconds($Segundos)
    while ((Get-Date) -lt $fin) {
        curl.exe -s -o NUL -X POST http://localhost:8001/checkout
        curl.exe -s -o NUL "http://localhost:8003/inventory/prod-$('{0:d3}' -f (Get-Random -Min 1 -Max 20))"
        Start-Sleep -Milliseconds 200
    }
}

function Contar-AlertasPorTipo {
    try {
        $r = Invoke-RestMethod -Uri "$PROM/api/v1/alerts" -TimeoutSec 5
        $todas = @($r.data.alerts | Where-Object { $_.state -eq "firing" })
        return [PSCustomObject]@{
            dinamicas = @($todas | Where-Object { $_.labels.deteccion -eq "dinamica" }).Count
            estaticas = @($todas | Where-Object { $_.labels.deteccion -eq "estatica" }).Count
            total     = $todas.Count
        }
    } catch {
        return [PSCustomObject]@{ dinamicas = 0; estaticas = 0; total = 0 }
    }
}

# ===============================================================
Write-Host ""
Write-Host "===================================================" -ForegroundColor Yellow
Write-Host "  MODULO D - Chaos Engineering controlado" -ForegroundColor Yellow
Write-Host "===================================================" -ForegroundColor Yellow

# -- Trafico de calentamiento para construir el baseline --
Write-Host ""
Write-Host "[BASELINE] Generando trafico para construir la linea base..." -ForegroundColor Cyan
Write-Host "           El baseline movil necesita datos previos para" -ForegroundColor Gray
Write-Host "           que el umbral dinamico tenga sentido." -ForegroundColor Gray
Generar-Trafico -Segundos 90

$controlPrevio = Contar-AlertasPorTipo
Write-Host ""
Write-Host "   Alertas activas antes de los experimentos:" -ForegroundColor Gray
Write-Host "     dinamicas: $($controlPrevio.dinamicas)   estaticas: $($controlPrevio.estaticas)"

# ===============================================================
#  EXPERIMENTO 1 - Latencia de red en service-b
# ===============================================================
Write-Host ""
Write-Host "===================================================" -ForegroundColor Red
Write-Host "  EXPERIMENTO 1 - Latencia 200ms en service-b" -ForegroundColor Red
Write-Host "===================================================" -ForegroundColor Red
Write-Host "  Herramienta : tc netem (kernel)"
Write-Host "  Blast radius: 1 de 8 contenedores"
Write-Host "  Duracion    : hasta deteccion + margen"
Write-Host ""

docker run --rm --net container:service-b --cap-add NET_ADMIN `
  gaiadocker/iproute2 qdisc add dev eth0 root netem delay 200ms 10ms distribution normal

docker run --rm --net container:service-b --cap-add NET_ADMIN `
  gaiadocker/iproute2 qdisc show dev eth0 | Tee-Object "$OUT\exp1-tc-activo.txt"

# Trafico en segundo plano mientras medimos el MTTD
$job1 = Start-Job -ScriptBlock {
    $fin = (Get-Date).AddSeconds(200)
    while ((Get-Date) -lt $fin) {
        curl.exe -s -o NUL -X POST http://localhost:8001/checkout
        Start-Sleep -Milliseconds 200
    }
}

$mttd1 = Medir-MTTD -TimeoutSeg 180 -Experimento "1-latencia-service-b"
$controlExp1 = Contar-AlertasPorTipo

Stop-Job $job1 -ErrorAction SilentlyContinue
Remove-Job $job1 -Force -ErrorAction SilentlyContinue

Write-Host ""
Write-Host "  Rollback del experimento 1..." -ForegroundColor Yellow
docker run --rm --net container:service-b --cap-add NET_ADMIN `
  gaiadocker/iproute2 qdisc del dev eth0 root
docker run --rm --net container:service-b --cap-add NET_ADMIN `
  gaiadocker/iproute2 qdisc show dev eth0 | Tee-Object "$OUT\exp1-tc-eliminado.txt"

$mttd1 | ConvertTo-Json -Depth 3 | Out-File "$OUT\exp1-mttd.json" -Encoding utf8

Write-Host "  Esperando 90 s a que las alertas se apaguen..." -ForegroundColor Gray
Start-Sleep -Seconds 90

# ===============================================================
#  EXPERIMENTO 2 - Tasa de error del 10 % en data-service
# ===============================================================
Write-Host ""
Write-Host "===================================================" -ForegroundColor Red
Write-Host "  EXPERIMENTO 2 - Error rate 10% en data-service" -ForegroundColor Red
Write-Host "===================================================" -ForegroundColor Red
Write-Host "  Herramienta : variable de entorno CHAOS_ERROR_RATE"
Write-Host "  Blast radius: 1 de 8 contenedores"
Write-Host ""

$env:CHAOS_ERROR_RATE = "0.1"
docker compose up -d --force-recreate data-service | Out-Null
Start-Sleep -Seconds 20

Write-Host "   Verificando la inyeccion:" -ForegroundColor Gray
curl.exe -s http://localhost:8003/healthz | Tee-Object "$OUT\exp2-config-activa.txt"
Write-Host ""

$job2 = Start-Job -ScriptBlock {
    $fin = (Get-Date).AddSeconds(200)
    while ((Get-Date) -lt $fin) {
        $id = '{0:d3}' -f (Get-Random -Min 1 -Max 20)
        curl.exe -s -o NUL "http://localhost:8003/inventory/prod-$id"
        Start-Sleep -Milliseconds 150
    }
}

$mttd2 = Medir-MTTD -TimeoutSeg 180 -Experimento "2-error-rate-data-service"
$controlExp2 = Contar-AlertasPorTipo

Stop-Job $job2 -ErrorAction SilentlyContinue
Remove-Job $job2 -Force -ErrorAction SilentlyContinue

Write-Host ""
Write-Host "  Rollback del experimento 2..." -ForegroundColor Yellow
$env:CHAOS_ERROR_RATE = "0"
docker compose up -d --force-recreate data-service | Out-Null
Start-Sleep -Seconds 15
curl.exe -s http://localhost:8003/healthz | Tee-Object "$OUT\exp2-config-eliminada.txt"

$mttd2 | ConvertTo-Json -Depth 3 | Out-File "$OUT\exp2-mttd.json" -Encoding utf8

# ===============================================================
#  RESUMEN
# ===============================================================
Write-Host ""
Write-Host ""
Write-Host "===================================================" -ForegroundColor Yellow
Write-Host "  RESUMEN DEL MODULO D" -ForegroundColor Yellow
Write-Host "===================================================" -ForegroundColor Yellow
Write-Host ""
Write-Host ("  {0,-32}{1,12}{2,12}" -f "Experimento","MTTD (s)","Objetivo")
Write-Host ("  {0,-32}{1,12}{2,12}" -f "1 . Latencia service-b", $mttd1.mttd_segundos, $(if($mttd1.objetivo_cumplido){"CUMPLE"}else{"NO"}))
Write-Host ("  {0,-32}{1,12}{2,12}" -f "2 . Error rate data-service", $mttd2.mttd_segundos, $(if($mttd2.objetivo_cumplido){"CUMPLE"}else{"NO"}))
Write-Host ""
Write-Host "  Comparativa de deteccion (Modulo B):" -ForegroundColor Cyan
Write-Host ("    {0,-28}{1,10}{2,10}" -f "Momento","Dinamicas","Estaticas")
Write-Host ("    {0,-28}{1,10}{2,10}" -f "Antes de los experimentos", $controlPrevio.dinamicas, $controlPrevio.estaticas)
Write-Host ("    {0,-28}{1,10}{2,10}" -f "Durante experimento 1", $controlExp1.dinamicas, $controlExp1.estaticas)
Write-Host ("    {0,-28}{1,10}{2,10}" -f "Durante experimento 2", $controlExp2.dinamicas, $controlExp2.estaticas)
Write-Host ""

$resumen = [PSCustomObject]@{
    experimento_1 = $mttd1
    experimento_2 = $mttd2
    comparativa_alertas = [PSCustomObject]@{
        antes    = $controlPrevio
        durante_exp1 = $controlExp1
        durante_exp2 = $controlExp2
    }
}
$resumen | ConvertTo-Json -Depth 5 | Out-File "$OUT\resumen-modulo-d.json" -Encoding utf8

Write-Host "  Evidencias guardadas en $OUT\" -ForegroundColor Cyan
Write-Host ""
