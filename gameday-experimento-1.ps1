$RESULTADOS = "docs\gameday"
New-Item -ItemType Directory -Force -Path $RESULTADOS | Out-Null

function Medir-Latencia {
    param([int]$N = 40, [string]$Etiqueta)
    $tiempos = @(); $errores = 0
    for ($i = 1; $i -le $N; $i++) {
        $t0 = Get-Date
        try {
            $r = curl.exe -s -o NUL -w "%{http_code}" -X POST http://localhost:8001/checkout
            if ($r -ne "200" -and $r -ne "402") { $errores++ }
        } catch { $errores++ }
        $tiempos += ((Get-Date) - $t0).TotalMilliseconds
    }
    $ord = $tiempos | Sort-Object
    $res = [PSCustomObject]@{
        fase = $Etiqueta; peticiones = $N
        p50_ms = [math]::Round($ord[[math]::Floor($ord.Count*0.50)],1)
        p95_ms = [math]::Round($ord[[math]::Floor($ord.Count*0.95)],1)
        p99_ms = [math]::Round($ord[[math]::Min([math]::Floor($ord.Count*0.99),$ord.Count-1)],1)
        min_ms = [math]::Round(($ord | Select-Object -First 1),1)
        max_ms = [math]::Round(($ord | Select-Object -Last 1),1)
        errores = $errores; timestamp = (Get-Date -Format "yyyy-MM-dd HH:mm:ss")
    }
    Write-Host ""
    Write-Host "  -- $Etiqueta --" -ForegroundColor Cyan
    Write-Host "     p50: $($res.p50_ms) ms   p95: $($res.p95_ms) ms   p99: $($res.p99_ms) ms"
    Write-Host "     min: $($res.min_ms) ms   max: $($res.max_ms) ms   errores: $errores"
    return $res
}

Write-Host ""
Write-Host "===================================================" -ForegroundColor Yellow
Write-Host "  GAME DAY - Experimento 1: latencia de red" -ForegroundColor Yellow
Write-Host "===================================================" -ForegroundColor Yellow

Write-Host ""
Write-Host "[FASE 1] Midiendo estado estable..." -ForegroundColor Green
$baseline = Medir-Latencia -N 40 -Etiqueta "ESTADO ESTABLE"
$baseline | ConvertTo-Json | Out-File "$RESULTADOS\01-baseline.json" -Encoding utf8

Write-Host ""
Write-Host "[FASE 2] Inyectando 200ms con tc netem..." -ForegroundColor Red
docker run --rm --net container:service-b --cap-add NET_ADMIN gaiadocker/iproute2 qdisc add dev eth0 root netem delay 200ms 10ms distribution normal
docker run --rm --net container:service-b --cap-add NET_ADMIN gaiadocker/iproute2 qdisc show dev eth0 | Tee-Object "$RESULTADOS\02-tc-qdisc-activo.txt"
Start-Sleep -Seconds 5

Write-Host ""
Write-Host "[FASE 3] Midiendo bajo caos..." -ForegroundColor Red
$caos = Medir-Latencia -N 40 -Etiqueta "BAJO CAOS"
$caos | ConvertTo-Json | Out-File "$RESULTADOS\03-durante-caos.json" -Encoding utf8

Write-Host ""
Write-Host "[FASE 4] Rollback..." -ForegroundColor Yellow
docker run --rm --net container:service-b --cap-add NET_ADMIN gaiadocker/iproute2 qdisc del dev eth0 root
docker run --rm --net container:service-b --cap-add NET_ADMIN gaiadocker/iproute2 qdisc show dev eth0 | Tee-Object "$RESULTADOS\04-tc-qdisc-eliminado.txt"
Start-Sleep -Seconds 10

Write-Host ""
Write-Host "[FASE 5] Verificando recuperacion..." -ForegroundColor Green
$recuperacion = Medir-Latencia -N 40 -Etiqueta "POST-RECUPERACION"
$recuperacion | ConvertTo-Json | Out-File "$RESULTADOS\05-recuperacion.json" -Encoding utf8

$deg = [math]::Round((($caos.p95_ms - $baseline.p95_ms) / $baseline.p95_ms) * 100, 1)
$res = [math]::Round((($recuperacion.p95_ms - $baseline.p95_ms) / $baseline.p95_ms) * 100, 1)

Write-Host ""
Write-Host "===================================================" -ForegroundColor Yellow
Write-Host "  RESUMEN DEL EXPERIMENTO" -ForegroundColor Yellow
Write-Host "===================================================" -ForegroundColor Yellow
Write-Host ""
Write-Host ("  {0,-22}{1,10}{2,10}{3,10}" -f "Fase","p50","p95","p99")
Write-Host ("  {0,-22}{1,10}{2,10}{3,10}" -f "Estado estable",$baseline.p50_ms,$baseline.p95_ms,$baseline.p99_ms)
Write-Host ("  {0,-22}{1,10}{2,10}{3,10}" -f "Bajo caos",$caos.p50_ms,$caos.p95_ms,$caos.p99_ms) -ForegroundColor Red
Write-Host ("  {0,-22}{1,10}{2,10}{3,10}" -f "Post-recuperacion",$recuperacion.p50_ms,$recuperacion.p95_ms,$recuperacion.p99_ms) -ForegroundColor Green
Write-Host ""
Write-Host "  Degradacion p95 durante el caos:   +$deg %"
Write-Host "  Desviacion residual tras rollback: $res %"
Write-Host ""
@($baseline,$caos,$recuperacion) | ConvertTo-Json | Out-File "$RESULTADOS\resumen-completo.json" -Encoding utf8
Write-Host "  Resultados en $RESULTADOS\" -ForegroundColor Cyan
Write-Host ""
