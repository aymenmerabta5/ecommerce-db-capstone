$ErrorActionPreference = 'Stop'
Set-Location (Split-Path $PSScriptRoot -Parent)

Write-Host '== starting neo4j + incremental sync'
docker compose up -d --build neo4j sync
if ($LASTEXITCODE -ne 0) { throw 'docker compose up failed' }

Write-Host '== waiting for neo4j'
$deadline = (Get-Date).AddMinutes(3)
while ($true) {
    docker compose exec -T neo4j cypher-shell -u neo4j -p capstone123 'RETURN 1' *> $null
    if ($LASTEXITCODE -eq 0) { break }
    if ((Get-Date) -gt $deadline) { throw 'neo4j did not become ready' }
    Start-Sleep -Seconds 3
}

Write-Host '== applying graph constraints and indexes'
docker compose exec -T neo4j cypher-shell -u neo4j -p capstone123 -f /nosql/model.cypher
if ($LASTEXITCODE -ne 0) { throw 'model.cypher failed' }

Write-Host '== waiting for the initial projection (first run only)'
$deadline = (Get-Date).AddMinutes(15)
while ($true) {
    $out = docker compose exec -T neo4j cypher-shell -u neo4j -p capstone123 --format plain `
        "MATCH (s:SyncState {name:'ecommerce'}) WHERE s.bootstrapped_at IS NOT NULL RETURN count(s) AS ready;" 2>&1 | Out-String
    if ($LASTEXITCODE -eq 0 -and $out -match '(?m)^1\s*$') { break }
    if ((Get-Date) -gt $deadline) {
        docker compose logs --tail 50 sync
        throw 'sync bootstrap did not finish; see the log above'
    }
    Start-Sleep -Seconds 3
}

Write-Host '== running graph queries'
$out = docker compose exec -T neo4j cypher-shell -u neo4j -p capstone123 -f /nosql/queries.cypher 2>&1 | Out-String
if ($LASTEXITCODE -ne 0) { throw 'queries.cypher failed' }
$out | Out-File -FilePath nosql/results.txt -Encoding utf8
Write-Host $out

Write-Host '== profiling graph queries (dbHits and rows per traversal)'
$out = docker compose exec -T neo4j cypher-shell -u neo4j -p capstone123 -f /nosql/metrics.cypher 2>&1 | Out-String
if ($LASTEXITCODE -ne 0) { throw 'metrics.cypher failed' }
$out | Out-File -FilePath nosql/metrics.txt -Encoding utf8
Write-Host $out

Write-Host 'Saved to nosql/results.txt and nosql/metrics.txt'
