#requires -Version 7.5
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'WUD-SQLite-Locks.ps1')

$script:Root = 'D:\Docker\Maintenance\WUD-Custom-Updates'
$script:BackupRoot = Join-Path $script:Root 'Backups'
$script:NotificationRoot = 'D:\Docker\Maintenance\Notification-ServiceAPI'
$script:WorkerPath = Join-Path $PSScriptRoot 'Invoke-WUD-SQLite-Backup-Retention.ps1'
$script:StatePath = Join-Path $script:BackupRoot 'sqlite-retention-notification-state.json'
$script:LogPath = $null
$script:RunId = [guid]::NewGuid().ToString('N')

function Write-Log {
    param([Parameter(Mandatory)][string]$Message)
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    if ($script:LogPath) {
        try { Add-Content -LiteralPath $script:LogPath -Value $line -Encoding utf8 }
        catch { Write-Warning "Could not append retention notification log: $($_.Exception.Message)" }
    }
}

function Write-JsonAtomic {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][hashtable]$Value)
    $temporary = "$Path.$($script:RunId).tmp"
    $json = ConvertTo-Json -InputObject $Value -Depth 12
    Set-Content -LiteralPath $temporary -Value $json -Encoding utf8NoBOM
    Move-Item -LiteralPath $temporary -Destination $Path -Force
}

function Read-NotificationState {
    if (-not (Test-Path -LiteralPath $script:StatePath -PathType Leaf)) {
        return @{
            schema = 1
            status = 'Healthy'
            transition_id = ''
            attention_notification_accepted = $false
            last_failure = ''
        }
    }
    $item = Get-Item -LiteralPath $script:StatePath -Force -ErrorAction Stop
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw 'Retention notification state is a reparse point.'
    }
    $state = Get-Content -LiteralPath $script:StatePath -Raw -ErrorAction Stop |
        ConvertFrom-Json -AsHashtable -DateKind String -ErrorAction Stop
    if ($state.schema -ne 1 -or $state.status -notin @('Healthy','Attention') -or
        ($state.status -eq 'Attention' -and [string]::IsNullOrWhiteSpace([string]$state.transition_id))) {
        throw 'Retention notification state is invalid. Refusing to overwrite it.'
    }
    return $state
}

function Get-ServiceApiTarget {
    $settingsPath = Join-Path $script:NotificationRoot 'bridge-settings.json'
    $submitPath = Join-Path $script:NotificationRoot 'Submit-UnifiedEvent.ps1'
    if (-not (Test-Path -LiteralPath $settingsPath -PathType Leaf) -or
        -not (Test-Path -LiteralPath $submitPath -PathType Leaf)) {
        throw 'Existing ServiceAPI bridge settings or Submit-UnifiedEvent.ps1 is missing.'
    }
    $config = Get-Content -LiteralPath $settingsPath -Raw -ErrorAction Stop |
        ConvertFrom-Json -AsHashtable -ErrorAction Stop
    $targets = $config.targets
    if (-not $targets.watcher -or
        $targets.watcher -cne $targets.available -or
        $targets.watcher -cne $targets.rollback -or
        $targets.watcher -ceq $targets.kuma) {
        throw 'Dedicated WUD ServiceAPI destination validation failed.'
    }
    return [pscustomobject]@{ Url = [string]$targets.watcher; SubmitPath = $submitPath }
}

function Send-RetentionNotification {
    param(
        [Parameter(Mandatory)][ValidateSet('Attention','Recovered')][string]$Kind,
        [Parameter(Mandatory)][string]$Message,
        [Parameter(Mandatory)][string]$TransitionId
    )
    $target = Get-ServiceApiTarget
    $title = if ($Kind -eq 'Attention') {
        'WUD SQLite Backup Retention | Attention Required'
    } else {
        'WUD SQLite Backup Retention | Recovered'
    }
    $color = if ($Kind -eq 'Attention') { 15548997 } else { 5763719 }
    $detail = $Message.Substring(0, [Math]::Min(900, $Message.Length))
    $payload = @{
        username = 'WUD Infrastructure Backup | PC'
        content = ''
        # ServiceAPI preserved-payload contract accepts exactly the parse property.
        # An empty list disables every mention type without adding unsupported keys.
        allowed_mentions = @{
            parse = @()
        }
        embeds = @(
            @{
                title = $title
                description = $detail
                color = $color
                fields = @(
                    @{ name = 'Backup root'; value = $script:BackupRoot; inline = $false },
                    @{ name = 'Details'; value = $detail; inline = $false }
                )
                timestamp = [datetime]::UtcNow.ToString('o')
                footer = @{ text = 'PC Server | Asia/Amman' }
            }
        )
    }
    $payloadJson = ConvertTo-Json -InputObject $payload -Depth 20 -Compress
    $seed = "WUD SQLite Backup Retention`n$Kind`n$TransitionId"
    $eventId = [Convert]::ToHexString(
        [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($seed))
    ).ToLowerInvariant()
    $submitPath = [string]$target.SubmitPath
    $reply = & $submitPath -Source 'WUD SQLite Backup Retention' -PayloadJson $payloadJson `
        -DestinationUrl $target.Url -EventId $eventId
    if ($null -eq $reply -or $reply.accepted -ne $true) {
        throw "ServiceAPI did not acknowledge the retention $Kind notification."
    }
    Write-Log "PASS: ServiceAPI accepted the retention $Kind notification (no mentions)."
}

function Invoke-RetentionWorker {
    if (-not (Test-Path -LiteralPath $script:WorkerPath -PathType Leaf)) {
        throw 'Retention worker is missing from the installed automation directory.'
    }
    $pwshPath = (Get-Process -Id $PID -ErrorAction Stop).Path
    $psi = [Diagnostics.ProcessStartInfo]::new($pwshPath)
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    foreach ($arg in @('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',$script:WorkerPath,'-Mode','Apply')) {
        $psi.ArgumentList.Add([string]$arg)
    }
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $psi
    try {
        if (-not $process.Start()) { throw 'Retention worker process did not start.' }
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit((6 * 60 + 20) * 60 * 1000)) {
            try { $process.Kill($true) } catch {}
            throw 'Retention worker exceeded its six-hour, 20-minute execution limit.'
        }
        if (-not [Threading.Tasks.Task]::WaitAll(
            [Threading.Tasks.Task[]]@($stdoutTask,$stderrTask), 10000
        )) { throw 'Retention worker output streams did not close.' }
        $lockFailure = $null
        foreach ($line in ([string]$stdoutTask.Result -split "`r?`n")) {
            if (-not [string]::IsNullOrWhiteSpace($line)) { Write-Log "WORKER: $line" }
            if ($line -match '^\[.+?\] LOCK TIMEOUT: (.+)$') { $lockFailure = $Matches[1] }
        }
        foreach ($line in ([string]$stderrTask.Result -split "`r?`n")) {
            if (-not [string]::IsNullOrWhiteSpace($line)) { Write-Log "WORKER STDERR: $line" }
        }
        return @{ ExitCode = $process.ExitCode; LockFailure = $lockFailure }
    }
    finally { $process.Dispose() }
}

$exitCode = 0
$runLock = $null
try {
    if (-not (Test-Path -LiteralPath $script:Root -PathType Container) -or
        -not (Test-Path -LiteralPath $script:BackupRoot -PathType Container)) {
        throw 'WUD maintenance or backup root is missing.'
    }
    foreach ($path in @($script:Root,$script:BackupRoot)) {
        $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Approved path is a reparse point: $path"
        }
    }
    $logRoot = Join-Path $script:Root 'backup-logs'
    New-Item -ItemType Directory -Path $logRoot -Force | Out-Null
    $script:LogPath = Join-Path $logRoot ("sqlite-retention-scheduled-{0}.log" -f (Get-Date -Format 'yyyyMMdd-HHmmss-fff'))
    $runLock = Open-WudSQLiteRunLock (Join-Path $logRoot 'sqlite-retention-run.lock')
    if (-not $runLock) {
        Write-Log 'SKIP: WUD SQLite retention is already running.'
        exit 0
    }
    Write-Log 'START: scheduled WUD SQLite backup retention with ServiceAPI transition notifications.'
    $state = Read-NotificationState
    $workerFailure = ''
    try { $worker = Invoke-RetentionWorker }
    catch {
        $worker = @{ ExitCode = 1; LockFailure = $null }
        $workerFailure = $_.Exception.Message
        Write-Log "Retention worker launch/execution exception: $workerFailure"
    }
    $workerExit = $worker.ExitCode
    if ($workerExit -eq 75 -and $worker.LockFailure) {
        try {
            Send-RetentionNotification -Kind Attention -Message (
                'The scheduled WUD SQLite backup retention run was deferred. ' + $worker.LockFailure
            ) -TransitionId $script:RunId
        } catch {
            Write-Log "WARNING: ServiceAPI notification failed: $($_.Exception.Message)"
        }
        throw $worker.LockFailure
    }
    if ($workerExit -ne 0) {
        $reason = if ($workerFailure) {
            "Retention worker launch/execution failed: $workerFailure"
        } else {
            "Retention worker exited with code $workerExit. Review the sqlite-retention log in $logRoot."
        }
        if ($state.status -ne 'Attention') {
            $state = @{
                schema = 1
                status = 'Attention'
                transition_id = [guid]::NewGuid().ToString('N')
                first_failure_utc = [datetime]::UtcNow.ToString('o')
                attention_notification_accepted = $false
                last_failure = $reason
            }
            Write-JsonAtomic -Path $script:StatePath -Value $state
        } else {
            $state.last_failure = $reason
            Write-JsonAtomic -Path $script:StatePath -Value $state
        }
        if (-not [bool]$state.attention_notification_accepted) {
            try {
                Send-RetentionNotification -Kind Attention -Message (
                    'The scheduled WUD SQLite backup retention run failed. No unverified backup was intentionally selected for deletion. Details: ' + $reason
                ) -TransitionId ([string]$state.transition_id)
                $state.attention_notification_accepted = $true
                $state.last_attention_notification_utc = [datetime]::UtcNow.ToString('o')
                Write-JsonAtomic -Path $script:StatePath -Value $state
            } catch { Write-Log "WARNING: retention attention notification remains pending: $($_.Exception.Message)" }
        }
        throw $reason
    }

    if ($state.status -eq 'Attention') {
        if (-not [bool]$state.attention_notification_accepted) {
            Send-RetentionNotification -Kind Attention -Message (
                'A prior WUD SQLite backup retention failure is being reported before recovery. Details: ' + [string]$state.last_failure
            ) -TransitionId ([string]$state.transition_id)
            $state.attention_notification_accepted = $true
            $state.last_attention_notification_utc = [datetime]::UtcNow.ToString('o')
            Write-JsonAtomic -Path $script:StatePath -Value $state
        }
        Send-RetentionNotification -Kind Recovered -Message (
            'WUD SQLite backup retention completed successfully. The previous retention failure has recovered.'
        ) -TransitionId ([string]$state.transition_id)
        $state.status = 'Healthy'
        $state.recovered_utc = [datetime]::UtcNow.ToString('o')
        $state.last_failure = ''
        Write-JsonAtomic -Path $script:StatePath -Value $state
    }
    Write-Log 'RETENTION SCHEDULED PASS.'
}
catch {
    $exitCode = 1
    Write-Log "ATTENTION: $($_.Exception.Message)"
}
finally {
    if ($runLock) { $runLock.Dispose() }
}
if ($exitCode -ne 0) { exit 1 }
exit 0
