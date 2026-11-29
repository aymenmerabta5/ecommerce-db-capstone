$ErrorActionPreference = 'Stop'
Set-Location (Split-Path $PSScriptRoot -Parent)
New-Item -ItemType Directory -Force -Path 'perf/results' | Out-Null
$log = 'perf/results/concurrency.txt'
'' | Out-File -FilePath $log -Encoding utf8

# Windows PowerShell 5.1 Tee-Object writes UTF-16 and would corrupt a UTF-8
# log mid-file, so every writer goes through this UTF-8 helper.
function Add-Log([string]$text) {
    $text | Out-File -FilePath $log -Append -Encoding utf8
}

function Invoke-Sql($file) {
    $out = docker compose exec -T postgres psql -U postgres -d ecommerce -v ON_ERROR_STOP=1 -f $file 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "SQL failed: $file" }
    Add-Log $out
}

# pgbench exits non-zero when a client aborts, which is the expected result for
# the fixed checkout. Native stderr must not become a terminating error here.
function Invoke-Pgbench($file) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = docker compose exec -T postgres pgbench -n -U postgres -d ecommerce `
        -c 2 -j 2 -t 1 -f $file 2>&1 | Out-String
    $ErrorActionPreference = $prev
    Add-Log $out
}

Invoke-Sql '/perf/naive_procedure.sql'
Invoke-Sql '/perf/concurrency_setup.sql'

Add-Log "=== NAIVE (read-then-write): 2 concurrent checkouts, stock = 1 ==="
Invoke-Pgbench '/perf/naive_call.sql'
Invoke-Sql '/perf/concurrency_check.sql'

Invoke-Sql '/perf/concurrency_setup.sql'

Add-Log "`n=== FIXED (conditional UPDATE): 2 concurrent checkouts, stock = 1 ==="
Invoke-Pgbench '/perf/fixed_call.sql'
Invoke-Sql '/perf/concurrency_check.sql'

Write-Host "`nSaved to $log"
