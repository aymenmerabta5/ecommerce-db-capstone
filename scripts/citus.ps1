$ErrorActionPreference = 'Stop'
Set-Location (Split-Path $PSScriptRoot -Parent)
New-Item -ItemType Directory -Force -Path 'data', 'perf/results' | Out-Null

Write-Host '== starting citus profile'
docker compose --profile citus up -d
if ($LASTEXITCODE -ne 0) { throw 'citus compose up failed' }

foreach ($n in @('citus-coordinator', 'citus-worker-1', 'citus-worker-2', 'citus-worker-3')) {
    $deadline = (Get-Date).AddMinutes(4)
    while ($true) {
        docker compose exec -T $n pg_isready -U postgres -d ecommerce *> $null
        if ($LASTEXITCODE -eq 0) { break }
        if ((Get-Date) -gt $deadline) { throw "$n did not become ready" }
        Start-Sleep -Seconds 3
    }
}

foreach ($w in @('citus-worker-1', 'citus-worker-2', 'citus-worker-3')) {
    docker compose exec -T $w psql -U postgres -d ecommerce -c 'CREATE EXTENSION IF NOT EXISTS citus;'
    if ($LASTEXITCODE -ne 0) { throw "citus extension failed on $w" }
}

function Invoke-Citus($file) {
    docker compose exec -T citus-coordinator psql -U postgres -d ecommerce -v ON_ERROR_STOP=1 -f $file
    if ($LASTEXITCODE -ne 0) { throw "citus SQL failed: $file" }
}

Write-Host '== registering workers'
Invoke-Citus '/sql/01_cluster.sql'

Write-Host '== creating reference + distributed tables'
Invoke-Citus '/sql/02_schema.sql'

Write-Host '== exporting 1M orders from the single node'
docker compose exec -T postgres psql -U postgres -d ecommerce -v ON_ERROR_STOP=1 -f /sql/citus/00_export.sql
if ($LASTEXITCODE -ne 0) { throw 'export failed' }

Write-Host '== loading into Citus'
Invoke-Citus '/sql/03_load.sql'

Write-Host '== single-node measurement'
$out = docker compose exec -T postgres psql -U postgres -d ecommerce -f /perf/citus_single.sql 2>&1 | Out-String
$out | Out-File -FilePath perf/results/citus_single.txt -Encoding utf8
Write-Host $out

Write-Host '== distributed measurement'
$out = docker compose exec -T citus-coordinator psql -U postgres -d ecommerce -v ON_ERROR_STOP=1 -f /sql/04_compare.sql 2>&1 | Out-String
$out | Out-File -FilePath perf/results/citus_cluster.txt -Encoding utf8
Write-Host $out

Write-Host 'Done. Results in perf/results/citus_*.txt'
