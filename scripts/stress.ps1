$ErrorActionPreference = 'Stop'
Set-Location (Split-Path $PSScriptRoot -Parent)
New-Item -ItemType Directory -Force -Path 'perf/results' | Out-Null
$log = 'perf/results/stress.txt'

Write-Host '== restocking every product to 1,000,000 units'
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

"=== sustained checkout throughput: 50 clients, 60 s, synchronous_commit=on ===" |
    Out-File $log -Encoding utf8
"50 clients, 8 threads, one 60 s run; progress every 10 s" | Out-File $log -Append -Encoding utf8
"" | Out-File $log -Append -Encoding utf8

# pgbench writes progress to stderr. Redirect through cmd so PowerShell does
# not wrap those lines in ErrorRecord decoration in the saved log.
$raw = 'perf\results\stress_raw.txt'
cmd /c "docker compose exec -T postgres pgbench -n -U postgres -d ecommerce -c 50 -j 8 -T 60 -P 10 -f /perf/checkout_pgbench.sql > $raw 2>&1"
$out = Get-Content $raw -Raw
$out | Out-File -FilePath $log -Append -Encoding utf8
Write-Host $out

Write-Host "Saved to $log"
