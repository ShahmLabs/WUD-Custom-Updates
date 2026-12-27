function Test-WudSQLiteLockContention {
    param([Exception]$Exception)
    $cause = $Exception.GetBaseException()
    return $cause -is [IO.IOException] -and ($cause.HResult -band 0xffff) -in @(32, 33)
}

function Open-WudSQLiteRunLock {
    param([string]$Path)
    try {
        return [IO.File]::Open($Path,'OpenOrCreate','ReadWrite','None')
    } catch {
        if (-not (Test-WudSQLiteLockContention $_.Exception)) { throw }
        return $null
    }
}

function Enter-WudSQLiteLocks {
    param([string]$Root, [switch]$Wait)
    $lockNames = @('coordinator.lock','managed-update.lock','sqlite-backup.lock')
    $remainingSeconds = if ($Wait) { 6 * 60 * 60 } else { 0 }
    $delaySeconds = 60
    $locks = [Collections.Generic.List[IDisposable]]::new()

    while ($true) {
        $acquired = $false
        try {
            foreach ($name in $lockNames) {
                $path = Join-Path $Root $name
                $locks.Add([IO.File]::Open($path,'OpenOrCreate','ReadWrite','None'))
            }
            foreach ($name in $lockNames) { Write-Log "PASS: exclusive lock acquired ($name)." }
            $acquired = $true
            return ,$locks
        } catch {
            if (-not (Test-WudSQLiteLockContention $_.Exception)) { throw }
        } finally {
            if (-not $acquired) {
                for ($i = $locks.Count - 1; $i -ge 0; $i--) { $locks[$i].Dispose() }
                $locks.Clear()
            }
        }

        if ($remainingSeconds -eq 0) {
            $message = "Another process holds $path."
            if ($Wait) {
                $message += ' The lock was still unavailable after six hours of retries. This job will try again at its next scheduled run.'
            }
            $failure = [TimeoutException]::new($message)
            $failure.Data['WudSQLiteLockContention'] = $true
            throw $failure
        }

        $sleepSeconds = [Math]::Min($delaySeconds, $remainingSeconds)
        Write-Log "WAIT: another process holds $path. Retrying in $($sleepSeconds / 60) minute(s)."
        Start-Sleep -Seconds $sleepSeconds
        $remainingSeconds -= $sleepSeconds
        $delaySeconds = [Math]::Min($delaySeconds * 2, 32 * 60)
    }
}
