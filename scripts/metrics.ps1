$ErrorActionPreference = 'Stop'
Set-Location (Split-Path $PSScriptRoot -Parent)
New-Item -ItemType Directory -Force -Path 'perf/results' | Out-Null
$log = 'perf/results/metrics.txt'
'' | Out-File -FilePath $log -Encoding utf8

function Add-Log([string]$text) {
    $text | Out-File -FilePath $log -Append -Encoding utf8
}

Write-Host '== restocking every product'
docker compose exec -T postgres psql -U postgres -d ecommerce -v ON_ERROR_STOP=1 -f /perf/restock_all.sql | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'restock failed' }

Write-Host '== settling (waiting for autovacuum, then vacuum + checkpoint)'
do {
    $n = docker compose exec -T postgres psql -U postgres -d ecommerce -tAc `
        "SELECT count(*) FROM pg_stat_activity WHERE backend_type = 'autovacuum worker';"
    if ([int]$n -gt 0) { Start-Sleep -Seconds 2 }
} while ([int]$n -gt 0)
docker compose exec -T postgres psql -U postgres -d ecommerce -v ON_ERROR_STOP=1 `
    -c "VACUUM (ANALYZE) shop.orders, shop.order_item, shop.inventory, shop.stock_movement;" `
    -c "CHECKPOINT;" | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'settle failed' }

Add-Log '=== controlled 30 s checkout window: 50 clients, 8 threads, statistics reset first ==='
$out = docker compose exec -T postgres sh /perf/metrics_run.sh 2>&1 | Out-String
Add-Log $out
Write-Host $out

Add-Log '=== cumulative dashboard for the same window ==='
$snap = docker compose exec -T postgres psql -U postgres -d ecommerce -v ON_ERROR_STOP=1 -f /sql/10_metrics.sql 2>&1 | Out-String
Add-Log $snap
Write-Host $snap

Write-Host "Saved to $log"
