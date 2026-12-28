#requires -Version 7.5
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
& {
    . (Join-Path $PSScriptRoot 'WUD-SQLite-Locks.ps1')
    function Write-Log { param([string]$Message) }
    $lockRoot = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $lockRoot
    $earlierPath = Join-Path $lockRoot 'coordinator.lock'
    $busyPath = Join-Path $lockRoot 'managed-update.lock'
    $blocker = [IO.File]::Open($busyPath,'OpenOrCreate','ReadWrite','None')
    $delays = [Collections.Generic.List[int]]::new()
    function Start-Sleep {
        param([int]$Seconds)
        $delays.Add($Seconds)
        [IO.File]::Open($earlierPath,'Open','ReadWrite','None').Dispose()
    }
    try {
        try {
            $locks = Enter-WudSQLiteLocks -Root $lockRoot -Wait
            foreach ($lock in $locks) { $lock.Dispose() }
            throw 'Acquisition unexpectedly succeeded while another process lock was held.'
        }
        catch [TimeoutException] {
            if (-not $_.Exception.Data['WudSQLiteLockContention'] -or
                $_.Exception.Message -notlike '*managed-update.lock*' -or
                $_.Exception.Message -notlike '*next scheduled*') { throw }
        }
        if (($delays -join ',') -ne '60,120,240,480,960,1920,1920,1920,1920,1920,1920,1920,1920,1920,1920,540') {
            throw "Unexpected retry schedule: $($delays -join ',')"
        }
        $blocker.Dispose()
        $locks = Enter-WudSQLiteLocks -Root $lockRoot -Wait
        try {
            if ($locks.Count -ne 3) { throw 'The lock set did not recover when contention cleared.' }
        } finally {
            foreach ($lock in $locks) { $lock.Dispose() }
        }
    } finally {
        $blocker.Dispose()
        foreach ($name in @('coordinator.lock','managed-update.lock','sqlite-backup.lock')) {
            Remove-Item -LiteralPath (Join-Path $lockRoot $name) -ErrorAction SilentlyContinue
        }
        Remove-Item -LiteralPath $lockRoot
    }
    Write-Host 'PASS: six-hour retry schedule, release of earlier locks, and recovery after contention.'
}

$worker = Join-Path $PSScriptRoot 'Invoke-WUD-SQLite-Backup-Retention.ps1'
if (-not (Test-Path -LiteralPath $worker -PathType Leaf)) {
    throw "Retention worker is missing: $worker"
}
$tokens = $null
$errors = $null
[System.Management.Automation.Language.Parser]::ParseFile($worker,[ref]$tokens,[ref]$errors) | Out-Null
if ($errors.Count -gt 0) {
    $errors | Format-List
    throw 'Retention worker PowerShell parser validation failed.'
}
Write-Host 'PASS: retention worker PowerShell parser validation.'
$pwsh = (Get-Process -Id $PID).Path
& $pwsh -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $worker -Mode FixtureTest
if ($LASTEXITCODE -ne 0) {
    throw "Isolated retention fixture tests failed with exit code $LASTEXITCODE."
}
Write-Host 'PASS: retention candidate tests completed. Production backup files were not referenced.'
