$ErrorActionPreference = 'Stop'
Set-Location (Split-Path $PSScriptRoot -Parent)

Write-Host '== starting postgres + neo4j'
docker compose up -d postgres neo4j
if ($LASTEXITCODE -ne 0) { throw 'docker compose up failed' }

Write-Host '== waiting for postgres'
$deadline = (Get-Date).AddMinutes(3)
while ($true) {
    docker compose exec -T postgres pg_isready -U postgres -d ecommerce *> $null
    if ($LASTEXITCODE -eq 0) { break }
    if ((Get-Date) -gt $deadline) { throw 'postgres did not become ready' }
    Start-Sleep -Seconds 2
}

$files = @('01_schema', '02_logic', '03_security', '04_seed_reference', '05_seed_bulk', '09_tuning')
foreach ($f in $files) {
    Write-Host "== $f.sql"
    docker compose exec -T postgres psql -U postgres -d ecommerce -v ON_ERROR_STOP=1 -f "/sql/$f.sql"
    if ($LASTEXITCODE -ne 0) { throw "$f.sql failed" }
}

Write-Host '== building the graph projection (no CSV)'
docker compose build sync
if ($LASTEXITCODE -ne 0) { throw 'sync image build failed' }
docker compose stop sync 2>$null
docker compose run --rm -e BOOTSTRAP_ONLY=1 -e FORCE_BOOTSTRAP=1 sync
if ($LASTEXITCODE -ne 0) { throw 'graph bootstrap failed' }
docker compose up -d sync
if ($LASTEXITCODE -ne 0) { throw 'sync start failed' }

Write-Host '== done: schema, logic, security, 1M orders / 3M lines, graph projection'
