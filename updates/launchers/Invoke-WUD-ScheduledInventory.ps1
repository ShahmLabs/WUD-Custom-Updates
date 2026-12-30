#requires -Version 7.5
$ErrorActionPreference = 'Stop'
$root = 'D:\Docker\Maintenance\WUD-Custom-Updates'
$coordinator = Join-Path $root 'Invoke-WUD-ProductionCoordinator.ps1'

function Test-WhisperStandby([datetime]$since) {
    if (Test-Path -LiteralPath (Join-Path $root 'production-deployment-approved.json')) { return $false }
    $files = @(Get-ChildItem -LiteralPath (Join-Path $root 'reconciliation') -Filter 'report-*.json' -File |
        Where-Object LastWriteTimeUtc -ge $since)
    if ($files.Count -ne 1 -or (Get-Item -LiteralPath (Join-Path $root 'registry-status.json')).LastWriteTimeUtc -lt $since) { return $false }
    $report = Get-Content -LiteralPath $files[0].FullName -Raw | ConvertFrom-Json
    $worker = 'local-whispersubs-gpu-worker'
    $proxy = 'local-whispersubs-chunk-proxy'
    $prefix = 'Production container missing or not healthy: '
    if ($report.DeploymentAllowed -isnot [bool] -or $report.DeploymentAllowed -or $report.Issues.Count -ne 2 -or
        ($prefix + $worker) -cnotin $report.Issues -or ($prefix + $proxy) -cnotin $report.Issues) { return $false }

    $status = Get-Content -LiteralPath "$env:LOCALAPPDATA\HomeLab\Coordinator\status.json" -Raw | ConvertFrom-Json -DateKind Utc
    $age = ([datetime]::UtcNow - $status.at).TotalSeconds
    if ($age -lt 0 -or $age -gt 120 -or !($status.large -or $status.gaming)) { return $false }
    foreach ($name in $worker,$proxy) {
        $check = $status.checks."Docker/$name"
        if (!$check.Up -or $check.Detail -cnotlike 'AWAC hold: *') { return $false }
    }
    $hold = Get-Content -LiteralPath 'C:\ProgramData\HomeLab\AWAC\gaming-whispersubs-pause.json' -Raw | ConvertFrom-Json
    if (($hold.monitors -join ',') -cne '110,111') { return $false }
    $state = @(& 'C:\Program Files\Docker\Docker\resources\bin\docker.exe' --context desktop-linux inspect --format '{{.Id}} {{.State.Status}} {{.State.ExitCode}} {{.State.Health.Status}}' $worker $proxy)
    if ($LASTEXITCODE -or $state.Count -ne 2 -or $state[0] -cne "$($hold.worker) exited 0 unhealthy" -or
        $state[1] -cnotmatch '^[a-f0-9]{64} running 0 unhealthy$') { return $false }
    $reply = Invoke-WebRequest -Uri 'http://127.0.0.1:9010/health' -NoProxy -SkipHttpErrorCheck -MaximumRedirection 0 -TimeoutSec 8
    return $reply.StatusCode -eq 503 -and ($reply.Content | ConvertFrom-Json).error -ceq '[Errno -2] Name or service not known'
}

$started = [datetime]::UtcNow
try {
    & $coordinator -Action Scheduled
} catch {
    # Only finish the inventory plan. Reconciliation still withholds deployment.
    if ($_.Exception.Message -cne 'Reconciliation incomplete; deployment withheld. No breaker or attempt reservation cleared.' -or
        !(Test-WhisperStandby $started)) { throw }
    & $coordinator -Action Plan
    Write-Host 'Inventory complete. Deployment withheld during verified WhisperSubs standby.'
}
