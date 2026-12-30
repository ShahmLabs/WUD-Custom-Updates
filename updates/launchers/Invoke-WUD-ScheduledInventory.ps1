#requires -Version 7.5
$ErrorActionPreference = 'Stop'
$root = 'D:\Docker\Maintenance\WUD-Custom-Updates'
$coordinator = Join-Path $root 'Invoke-WUD-ProductionCoordinator.ps1'

. (Join-Path $PSScriptRoot 'V19-Automatic\WudConflicts.ps1')

$started = [datetime]::UtcNow
try {
    & $coordinator -Action Scheduled
} catch {
    # Only finish the inventory plan. Reconciliation still withholds deployment.
    if (!(Test-WhisperStandby $root $started $_.Exception.Message)) { throw }
    & $coordinator -Action Plan
    Write-Host 'Inventory complete. Deployment withheld during verified WhisperSubs standby.'
}
