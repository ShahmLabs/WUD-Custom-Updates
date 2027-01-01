<#
.SYNOPSIS
Verify scheduled scans and the midnight report.
.DESCRIPTION
Verify the scheduled scan receipt independently of the daily task result and guard log. Refresh the daily push only with current evidence.
.EXAMPLE
Get-Help .\Monitor-WUD-ScheduledScans.ps1 -Full
.NOTES
Name: Monitor-WUD-ScheduledScans.ps1
Component: WUD
Maintainer: HomeLab
Execution: Scheduled
Trigger: \HomeLab\Docker\WUD\VerifyScanFreshness
Parameters: None
Dependencies: PowerShell 7, Task Scheduler, Kuma and the local notification relay
Permissions: Scheduled user with access to WUD configuration and state
Inputs: Scan receipts and the daily guard log
Outputs: Freshness state, notifications and verified daily status
Logging: Task Scheduler history and State/scheduled-scan-health.json
ExitCodes: Zero on success. Errors produce a nonzero result.
SideEffects: Writes monitoring state and sends heartbeat and transition events.
Recovery: Check job history and guard log before rechecking the missed slot.
#>
# UnifiedNotificationCallerV1
$ErrorActionPreference = 'Stop'

$root = 'D:\Docker\Compose\wud'
$scanPath = Join-Path $root 'event-watcher\state\kuma-scan.json'
$stateDir = Join-Path $root 'State'
$statePath = Join-Path $stateDir 'scheduled-scan-health.json'
$threshold = [TimeSpan]::FromHours(14)
$now = [datetimeoffset]::Now

New-Item -ItemType Directory -Path $stateDir -Force |
    Out-Null

$state = $null

if (Test-Path $statePath) {
    try {
        $state = Get-Content $statePath -Raw |
            ConvertFrom-Json -DateKind String
    }
    catch {
        Write-Warning "Invalid monitor state: $_"
    }
}

$scan = $null

if (Test-Path $scanPath) {
    try {
        $scan = Get-Content $scanPath -Raw |
            ConvertFrom-Json -DateKind String
    }
    catch {
        Write-Warning "Invalid scan state: $_"
    }
}

# Keep a stable baseline before the first new-format scan.
$firstSeen = if ($state -and $state.firstSeen) {
    [datetimeoffset]::Parse($state.firstSeen, [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
}
else {
    $now
}

$lastScan = $null

if ($scan -and $scan.scan_id) {
    $lastScan = [datetimeoffset]::Parse($scan.scan_id, [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
}

# Outside scheduled hours require a successful recovery record for this exact API scan.
$valid = $false
$completionPath = Join-Path $root 'State\Registry-Recovery\scan-completion.json'
if (Test-Path -LiteralPath $completionPath) {
    try {
        $receipt = Get-Content -LiteralPath $completionPath -Raw | ConvertFrom-Json -DateKind String
        $start = [datetimeoffset]::Parse([string]$receipt.startUtc, [cultureinfo]::InvariantCulture)
        $completed = [datetimeoffset]::Parse([string]$receipt.completedUtc, [cultureinfo]::InvariantCulture)
        $localStart = $start.ToOffset([TimeSpan]::FromHours(3))
        $inSlot = $localStart.Hour -in @(4,16)
        if (!$inSlot) {
            $recovery = Get-Content -LiteralPath (Join-Path $root 'State\Registry-Recovery\recovery.json') -Raw |
                ConvertFrom-Json -DateKind String
            if ($recovery.success -eq $true -and $recovery.scanStartUtc -and $receipt.registryStatus -eq 'up') {
                $slot = [datetimeoffset]::Parse($recovery.slot, [cultureinfo]::InvariantCulture).ToOffset($localStart.Offset)
                $inSlot = ($slot.Hour -in @(4,16) -and $slot.Minute -eq 0 -and
                    $start -eq [datetimeoffset]::Parse($recovery.scanStartUtc, [cultureinfo]::InvariantCulture) -and
                    $start -ge $slot -and $start -lt $slot.AddHours(12))
            }
        }
        $valid = ([string]$receipt.source -eq 'verified-api-scan' -and
            $receipt.pushed -eq $true -and [int]$receipt.watched -gt 0 -and
            $inSlot -and
            $completed -ge $start -and $completed -le $now -and
            $completed -le $start.AddMinutes(240))
        if ($valid -and (!$lastScan -or $start -gt $lastScan)) { $lastScan = $start }
    } catch {
        Write-Warning "Invalid API completion receipt, ignoring it: $_"
    }
}
$baseline = if ($lastScan) {
    $lastScan
}
else {
    $firstSeen
}

# Do not accept future timestamps.
if ($baseline -gt $now) {
    throw 'Scan timestamp is in the future.'
}

$age = $now - $baseline
# SCAN_DEADLINE_V1: 04:00 and 16:00, Amman UTC+03, 90 minute grace.
# Only a completed scan at/after the most recent elapsed deadline qualifies.
$grace = [TimeSpan]::FromMinutes(90)
$zone = [TimeSpan]::FromHours(3)
$cutoffLocal = $now.ToOffset($zone).Subtract($grace)
$dueCandidates = foreach ($dayOffset in @(-1,0)) {
    $day = $cutoffLocal.Date.AddDays($dayOffset)
    foreach ($hour in @(4,16)) {
        [datetimeoffset]::new($day.AddHours($hour),$zone)
    }
}
$requiredScan = @($dueCandidates | Where-Object { $_ -le $cutoffLocal } | Sort-Object -Descending | Select-Object -First 1)[0]
$stale = (-not $lastScan) -or ($lastScan -lt $requiredScan)

$previous = if ($state -and $state.status) {
    [string]$state.status
}
else {
    'UNKNOWN'
}

$current = if ($stale) {
    'STALE'
}
else {
    'HEALTHY'
}

# Persist observation independently of delivery. Retry unacknowledged transitions.
$notified = if ($state -and $state.PSObject.Properties['notifiedStatus']) { [string]$state.notifiedStatus } else { $previous }
$newState = @{
    firstSeen = $firstSeen.ToString('o')
    status = $current
    checkedAt = $now.ToString('o')
    lastScan = if ($lastScan) { $lastScan.ToString('o') } else { $null }
    notifiedStatus = $notified
}
function Save-ScanState {
    $temp = "$statePath.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        $newState | ConvertTo-Json | Set-Content -LiteralPath $temp -Encoding utf8
        Move-Item -LiteralPath $temp -Destination $statePath -Force
    } finally { if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force } }
}
Save-ScanState
if ($notified -ne $current -and ($current -eq 'STALE' -or $notified -eq 'STALE')) {
    # Reuse the existing WUD watcher ServiceAPI relay route. Never expose the route token.
    $source = [IO.File]::ReadAllText((Join-Path $root 'event-watcher\watcher.rich.py'))
    $route = [regex]::Match($source, '(?m)^WEBHOOK\s*=\s*(?<resolver>_resolve_relay\(os\.environ,\s*)?"(?<route>http://host\.docker\.internal:8719/hook/[A-Za-z0-9_-]+/watcher)"(?(resolver)\))\s*$')
    if (!$route.Success) { throw 'Existing ServiceAPI watcher route not found; observation saved, delivery pending.' }
    $uri = [uri]$route.Groups['route'].Value
    $localUri = 'http://127.0.0.1:8719' + $uri.AbsolutePath + '?wait=true'
    $title = if ($stale) { 'WUD Scan | STALE' } else { 'WUD Scan | RECOVERED' }
    $description = if ($stale) { "Scheduled WUD scan missing past its deadline. Required scan: $requiredScan. Last scan: $baseline" } else { "Scheduled scans resumed. Last completed scan: $lastScan" }
    $payload = @{username='Docker Monitor | WUD'; embeds=@(@{title=$title; description=$description; color=if ($stale) {16776960} else {5763719}; timestamp=$now.UtcDateTime.ToString('o')})} | ConvertTo-Json -Depth 6
    try {
        $response = Invoke-WebRequest -Uri $localUri -Method Post -ContentType 'application/json' -Body $payload -TimeoutSec 30 -ErrorAction Stop
        if ([int]$response.StatusCode -ne 200) { throw 'Unexpected relay response.' }
        $ack = $response.Content | ConvertFrom-Json -DateKind String
        if (-not $ack.id) { throw 'Relay did not acknowledge message delivery.' }
    } catch { throw 'ServiceAPI relay delivery failed; observation saved and delivery will retry.' }
    $newState.notifiedStatus = $current
    Save-ScanState
} elseif ($notified -ne $current) {
    $newState.notifiedStatus = $current
    Save-ScanState
}
Write-Host "WUD scheduled scan: $current | Age: $([math]::Round($age.TotalMinutes)) min"

# Deliver each verified recovery once, independently of the registry-quality push.
if (!$stale -and $valid -and $lastScan -eq $start -and $completed -ge $now.AddHours(-1)) {
    $recoveryPath = Join-Path $stateDir 'Registry-Recovery\recovery.json'
    $stamp = Join-Path $stateDir 'Registry-Recovery\completion-reported.txt'
    $key = $start.UtcTicks.ToString()
    if ((Test-Path -LiteralPath $recoveryPath) -and
        (!(Test-Path -LiteralPath $stamp) -or [IO.File]::ReadAllText($stamp) -cne $key)) {
        $run = Get-Content -LiteralPath $recoveryPath -Raw | ConvertFrom-Json -DateKind String
        if ($run.success -eq $true -and $run.scanStartUtc -and
            [datetimeoffset]::Parse($run.scanStartUtc, [cultureinfo]::InvariantCulture) -eq $start -and
            $receipt.registryStatus -eq 'up' -and $run.lastApiReturned -eq $receipt.watched -and
            $run.lastObservedErrors -eq $receipt.errors -and [int]$receipt.errors -ge 0 -and
            [int]$receipt.errors * 2 -lt [int]$receipt.watched) {
            $message = "Recovered $($run.slot) at $($completed.LocalDateTime.ToString('yyyy-MM-dd HH:mm:ss')). Watched $([int]$receipt.watched), errors $([int]$receipt.errors)"
            try { & "$root\Send-WUDKumaHeartbeat.ps1" -Job Scan -Status up -Message $message | Out-Null }
            catch { throw 'Kuma did not acknowledge scheduled scan recovery' }
            [IO.File]::WriteAllText($stamp,$key)
        }
    }
}

# A push received during maintenance can leave Kuma without an UP sample
# when the window closes. Recheck the actual midnight job before refreshing.
function Get-DailyEvidence($now, $info, $lines) {
    $start = [datetime]$info.LastRunTime
    if ($now.LocalDateTime.TimeOfDay.TotalMinutes -lt 20) { return }
    if ($start.Date -ne $now.LocalDateTime.Date -or $start -gt $now.LocalDateTime -or $info.LastTaskResult -ne 0) {
        return 'down'
    }
    $last = @($lines | Where-Object { $_ -match 'Daily WUD scan (started|completed successfully)|ERROR:' })[-1]
    if ($last -notmatch '^\[(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)\] Daily WUD scan completed successfully\.$') { return 'down' }
    $finish = [datetime]::ParseExact($Matches[1], 'yyyy-MM-dd HH:mm:ss', [cultureinfo]::InvariantCulture)
    if ($finish -lt $start.AddSeconds(-1) -or $finish -gt $now.LocalDateTime) { return 'down' }
    return 'up'
}
$scheduler = New-Object -ComObject Schedule.Service
$scheduler.Connect()
$dailyTask = $scheduler.GetFolder('\HomeLab\Docker\WUD').GetTask('SendDailyReport')
if ($dailyTask.State -ne 4) { # TASK_STATE_RUNNING
    $info = [pscustomobject]@{ LastRunTime = $dailyTask.LastRunTime; LastTaskResult = $dailyTask.LastTaskResult }
    $evidence = Get-Content -LiteralPath "$root\Logs\wud-guard.log" -Tail 40 -ErrorAction Stop
    $health = Get-DailyEvidence $now $info $evidence
    $stamp = Join-Path $stateDir 'daily-verification.txt'
    $key = "$($now.ToString('yyyyMMddHH')) $health $($info.LastRunTime.Ticks)"
    if ($health -and (!(Test-Path -LiteralPath $stamp) -or [IO.File]::ReadAllText($stamp) -cne $key)) {
        $msg = if ($health -eq 'up') { "Verified daily WUD report from $($info.LastRunTime.ToString('yyyy-MM-dd HH:mm'))" }
               else { 'No successful WUD daily report for today' }
        & "$root\Send-WUDKumaHeartbeat.ps1" -Job Daily -Status $health -Message $msg | Out-Null
        [IO.File]::WriteAllText($stamp,$key)
    }
}
if ($stale) { throw 'Scheduled registry scan overdue. See State/scheduled-scan-health.json.' }
