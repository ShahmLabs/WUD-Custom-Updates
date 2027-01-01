#requires -Version 7.5
$ErrorActionPreference = 'Stop'
$root = 'D:\Docker\Maintenance\WUD-Custom-Updates'
$coordinator = Join-Path $root 'Invoke-WUD-ProductionCoordinator.ps1'

. (Join-Path $PSScriptRoot 'V19-Automatic\WudConflicts.ps1')

$wait = [Diagnostics.Stopwatch]::StartNew()
while ($true) {
    $started = [datetime]::UtcNow
    try {
        & $coordinator -Action Scheduled
        break
    } catch {
        # Only retry a scan that failed before acquiring its lock. Never replay a deployment.
        $failure = $_.Exception.Message
        $prefix = "Dispatcher failed: Scan; see $root\coordinator-runs\"
        if ($failure.StartsWith($prefix, [StringComparison]::Ordinal) -and $wait.Elapsed.TotalSeconds -lt 90) {
            $name = $failure.Substring($prefix.Length)
            if ($name -cmatch '^\d{8}-\d{6}-\d{3}\.log$') {
                $log = Get-Item -LiteralPath (Join-Path $root "coordinator-runs\$name")
                if ($log.LastWriteTimeUtc -ge $started -and $log.Length -le 4096 -and
                    ([string](Get-Content -LiteralPath $log.FullName -Raw)).Contains("cannot access the file '$root\managed-update.lock' because it is being used by another process")) {
                    Start-Sleep -Seconds 5
                    continue
                }
            }
        }
        # Only finish the inventory plan. Reconciliation still withholds deployment.
        if (!(Test-WhisperStandby $root $started $failure)) { throw }
        & $coordinator -Action Plan
        Write-Host 'Inventory complete. Deployment withheld during verified WhisperSubs standby.'
        break
    }
}
