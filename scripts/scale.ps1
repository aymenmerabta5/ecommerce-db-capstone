$ErrorActionPreference = 'Stop'
Set-Location (Split-Path $PSScriptRoot -Parent)
New-Item -ItemType Directory -Force -Path 'perf/results' | Out-Null
$log = 'perf/results/scale.txt'

Write-Host '== restocking every product'
docker compose exec -T postgres psql -U postgres -d ecommerce -v ON_ERROR_STOP=1 -f /perf/restock_all.sql | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'restock failed' }

# A benchmark must start from a settled state: the seed and the restock both
# leave work for autovacuum, and on a slow disk that background I/O would be
# charged to the first pgbench run. Wait it out, then vacuum and checkpoint.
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

function Invoke-Pgbench([int]$clients, [int]$seconds) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = docker compose exec -T postgres pgbench -n -U postgres -d ecommerce `
        -c $clients -j ([Math]::Min(8, $clients)) -T $seconds `
        -f /perf/checkout_pgbench.sql 2>&1
    $ErrorActionPreference = $prev
    return ($out | Out-String)
}

"=== checkout scaling: 60 s per point, 1M order table ===" |
    Out-File $log -Encoding utf8
"clients  tps        latency_ms  failed" | Out-File $log -Append -Encoding utf8

foreach ($c in @(10, 25, 50, 100)) {
    # Drain the previous point's dirty pages so each measurement starts from
    # the same place; otherwise the disk backlog is charged to the next run.
    docker compose exec -T postgres psql -U postgres -d ecommerce -c "CHECKPOINT;" | Out-Null
    Start-Sleep -Seconds 3
    $r    = Invoke-Pgbench $c 60
    $tps  = [regex]::Match($r, 'tps = ([0-9.]+)').Groups[1].Value
    $lat  = [regex]::Match($r, 'latency average = ([0-9.]+)').Groups[1].Value
    $fail = [regex]::Match($r, 'number of failed transactions: ([0-9]+)').Groups[1].Value
    $line = '{0,-8} {1,-10} {2,-11} {3}' -f $c, $tps, $lat, $fail
    Write-Host $line
    $line | Out-File $log -Append -Encoding utf8
}

Write-Host "Saved to $log"

