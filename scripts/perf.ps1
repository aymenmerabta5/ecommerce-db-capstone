$ErrorActionPreference = 'Stop'
Set-Location (Split-Path $PSScriptRoot -Parent)
New-Item -ItemType Directory -Force -Path 'perf/results' | Out-Null

function Invoke-Sql($file) {
    docker compose exec -T postgres psql -U postgres -d ecommerce -v ON_ERROR_STOP=1 -f $file
    if ($LASTEXITCODE -ne 0) { throw "SQL failed: $file" }
}

Invoke-Sql '/perf/drop_indexes.sql'

$before = 'perf/results/before.txt'
"=== BEFORE (no performance indexes) ===" | Out-File $before -Encoding utf8
foreach ($q in @('/perf/q1.sql', '/perf/q2.sql', '/perf/q3.sql')) {
    "`n--- $q ---" | Out-File $before -Append -Encoding utf8
    docker compose exec -T postgres psql -U postgres -d ecommerce -f $q 2>&1 |
        Out-File $before -Append -Encoding utf8
}

Invoke-Sql '/sql/06_indexes.sql'

$after = 'perf/results/after.txt'
"=== AFTER (B-tree + GIN) ===" | Out-File $after -Encoding utf8
foreach ($q in @('/perf/q1.sql', '/perf/q2.sql', '/perf/q3.sql')) {
    "`n--- $q ---" | Out-File $after -Append -Encoding utf8
    docker compose exec -T postgres psql -U postgres -d ecommerce -f $q 2>&1 |
        Out-File $after -Append -Encoding utf8
}

Write-Host "Wrote $before and $after"
