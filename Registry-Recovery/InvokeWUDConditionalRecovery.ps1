<#
.SYNOPSIS
Retry a failed WUD registry scan up to twice per slot.
.DESCRIPTION
Installation registers the task. A recovery run can request a scan and report its result to Kuma.
.EXAMPLE
Get-Help .\InvokeWUDConditionalRecovery.ps1 -Full
.NOTES
Name: InvokeWUDConditionalRecovery.ps1
Component: WUD registry recovery
Maintainer: HomeLab
Execution: Scheduled or manual
Trigger: \HomeLab\Docker\WUD\RecoverRegistry at 04:20, 04:50, 16:20 and 16:50 local time
Parameters: Install, RunRecovery or RunNow
Dependencies: Windows Script Host, PowerShell 7, Docker Desktop, WUD and Kuma
Permissions: Interactive task owner with access to WUD state and Docker
Inputs: Kuma scan state, WUD status and recovery counters
Outputs: Updated slot state and scan result
Logging: recovery-outcomes.log and windowless-last-output.log
ExitCodes: Zero on success or skip, nonzero on error
SideEffects: Installation registers the task. A recovery run can request a scan and report its result to Kuma.
Recovery: Inspect the last scan and recovery record before retrying. Preserve slot counters.
#>
[CmdletBinding(DefaultParameterSetName='Install')]
param(
    [Parameter(ParameterSetName='Install')][switch]$Install,
    [Parameter(ParameterSetName='Run')][switch]$RunRecovery,
    [Parameter(ParameterSetName='Now')][switch]$RunNow
)
$ErrorActionPreference = 'Stop'
$root='D:\Docker\Compose\wud'
$stateDir=Join-Path $root 'State\Registry-Recovery'
$installed=Join-Path $stateDir 'InvokeWUDConditionalRecovery.ps1'
$tokenFile=Join-Path $stateDir 'wud-token.dpapi.xml'
$stateFile=Join-Path $stateDir 'recovery.json'
$scanFile=Join-Path $root 'event-watcher\state\kuma-scan.json'
$qualityFile=Join-Path $root 'event-watcher\state\registry-quality-url.txt'
$taskName='RecoverRegistry'
$taskPath='\HomeLab\Docker\WUD\'
New-Item -ItemType Directory -Path $stateDir -Force | Out-Null
function Write-Outcome([string]$s) {
    $line = "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] $s"
    Write-Host $line
    try { Add-Content -LiteralPath (Join-Path $stateDir 'recovery-outcomes.log') -Value $line -Encoding utf8 -ErrorAction Stop } catch { Write-Warning 'Recovery outcome log unavailable' }
}
if ($PSCmdlet.ParameterSetName -eq 'Install') {
    if (!(Test-Path -LiteralPath $scanFile) -or !(Test-Path -LiteralPath $qualityFile)) { throw 'Existing WUD scan state or registry-quality heartbeat is missing.' }
    if (Get-ScheduledTask -TaskPath $taskPath -TaskName $taskName -ErrorAction SilentlyContinue) { throw "Task already exists: $taskName. No changes made." }
    $cred=Read-Host 'WUD personal API token (stored encrypted for this Windows user)' -AsSecureString
    $cred | Export-Clixml -LiteralPath $tokenFile
    # Restrict the encrypted token file to current Windows account and SYSTEM.
    $user=[System.Security.Principal.WindowsIdentity]::GetCurrent().Name
    & icacls.exe $stateDir /inheritance:r /grant:r "${user}:(OI)(CI)F" 'SYSTEM:(OI)(CI)F' | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Cannot secure recovery directory. Not installing task.' }
    if ($PSCommandPath -ne $installed) { Copy-Item -LiteralPath $PSCommandPath -Destination $installed -Force }
    $launcher=Join-Path $stateDir 'WUDRecoveryWindowless.exe'
    if(!(Test-Path -LiteralPath $launcher -PathType Leaf)){throw 'Windowless recovery launcher missing'}
    $action=New-ScheduledTaskAction -Execute $launcher -Argument ('"{0}"' -f $installed)
    $triggers=@('04:20','04:50','16:20','16:50') | ForEach-Object { New-ScheduledTaskTrigger -Daily -At $_ }
    $settings=New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 8) -MultipleInstances IgnoreNew -StartWhenAvailable
    $principal=New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
    Register-ScheduledTask -TaskPath $taskPath -TaskName $taskName -Action $action -Trigger $triggers -Settings $settings -Principal $principal -Description 'Only retries a failed WUD scheduled scan, maximum twice per slot. Preserves normal WUD schedule.' | Out-Null
    Write-Outcome 'INSTALLED: Conditional retry task at 04:20, 04:50, 16:20, 16:50. Normal WUD cron unchanged.'
    Write-Outcome 'Token encrypted for the current Windows user, task runs only in that signed-in account.'
    Write-Outcome ('Run: pwsh -NoProfile -ExecutionPolicy Bypass -File "{0}" -RunNow' -f $installed)
    exit 0
}
$managedGuard=$null
$lockPath=Join-Path $stateDir 'recovery.lock'
try { $lock=[System.IO.File]::Open($lockPath,[System.IO.FileMode]::OpenOrCreate,[System.IO.FileAccess]::ReadWrite,[System.IO.FileShare]::None) }
catch { Write-Outcome 'SKIP: another recovery attempt is running'; exit 0 }
try {
    $now=[datetimeoffset]::Now.ToOffset([TimeSpan]::FromHours(3))
    $slotHour=if($now.Hour -ge 16 -or $now.Hour -lt 4){16}else{4}
    $slotTime=[datetimeoffset]::new($now.Year,$now.Month,$now.Day,$slotHour,0,0,$now.Offset)
    if($slotTime -gt $now){ $slotTime=$slotTime.AddDays(-1) }
    # A machine that slept through both retries can catch up on the latest missed slot.
    if($now -lt $slotTime.AddMinutes(20) -or $now -ge $slotTime.AddHours(12).AddMinutes(-10)){
        Write-Outcome 'DEFERRED: too close to the regular scan'; exit 0
    }
    $slotId=$slotTime.ToString('yyyy-MM-ddTHH:mmzzz')
    if(!(Test-Path $scanFile)) { throw 'Scheduled scan state missing' }
    $scan=Get-Content -LiteralPath $scanFile -Raw | ConvertFrom-Json -DateKind String
        # WUD_DATE_PARSE_V3: explicit offsets are authoritative; legacy offset-free text is Jordan local time.
    $scanText = ([string]$scan.scan_id).Trim()
    $dateCulture = [System.Globalization.CultureInfo]::GetCultureInfo('en-US')
    $scanOffset = [datetimeoffset]::MinValue
    if ($scanText -match '(Z|[+-]\d{2}:\d{2})$' -and
        [datetimeoffset]::TryParse($scanText, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$scanOffset)) {
        $last = $scanOffset.ToOffset([TimeSpan]::FromHours(3))
    } else {
        $dateFormats = @('M/d/yyyy H:mm:ss','M/d/yyyy HH:mm:ss','d-MMM-yy H:mm:ss','dd-MMM-yy H:mm:ss','yyyy-MM-dd HH:mm:ss','yyyy-MM-ddTHH:mm:ss')
        $scanDate = $null
        foreach ($dateFormat in $dateFormats) {
            try {
                $scanDate = [datetime]::ParseExact($scanText, $dateFormat, $dateCulture, [Globalization.DateTimeStyles]::None)
                break
            } catch [System.FormatException] { }
        }
        if ($null -eq $scanDate) { throw "Unrecognized WUD scan_id: $scanText. No recovery scan triggered." }
        $last = [datetimeoffset]::new($scanDate, [TimeSpan]::FromHours(3))
    }
    # WUD_MISSED_SCAN_GUARD_V1: recognize successfully reported manual/recovery scans.
    # Never retroactively retry a slot that predates installation of this guard.
    $guardActivatedAt = [datetimeoffset]::Parse('2026-11-16T13:26:27.2814839+00:00', [cultureinfo]::InvariantCulture)
    $receiptFile = Join-Path $stateDir 'scan-completion.json'
    $receiptIsCurrent = $false
    if (Test-Path -LiteralPath $receiptFile) {
        try {
            $receipt = Get-Content -LiteralPath $receiptFile -Raw | ConvertFrom-Json -DateKind String
            $receiptStart = [datetimeoffset]::Parse([string]$receipt.startUtc, [cultureinfo]::InvariantCulture)
            $receiptIsCurrent = ([string]$receipt.source -eq 'verified-api-scan' -and
                $receipt.pushed -eq $true -and [int]$receipt.watched -gt 0 -and
                $receipt.registryStatus -eq 'up' -and [int]$receipt.errors -ge 0 -and
                ([int]$receipt.errors * 2 -lt [int]$receipt.watched) -and
                $receiptStart -ge $slotTime -and $receiptStart -le $now -and $receiptStart -lt $slotTime.AddHours(1))
        } catch { throw 'Invalid completed-scan success receipt; refusing duplicate scan' }
    }
    if ($receiptIsCurrent) { Write-Outcome 'SKIP: this slot already has an acknowledged successful scan report'; exit 0 }
    $scanInSlot = ($last -ge $slotTime -and $last -le $now -and $last -lt $slotTime.AddHours(12))
    if (-not $scanInSlot) {
        if ($slotTime -lt $guardActivatedAt) {
            Write-Outcome 'SKIP: missing scan in pre-installation slot; no retroactive retry'; exit 0
        }
        Write-Outcome 'RECOVERY: no completed scheduled scan in slot, treating as missed execution'
    } elseif ([int]$scan.errors -eq 0 -and [int]$scan.watched -gt 0) {
        Write-Outcome 'SKIP: scheduled scan already succeeded'; exit 0
    }
    $state=@{slot='';attempts=0;success=$false}
    if(Test-Path $stateFile){try {$state=Get-Content $stateFile -Raw | ConvertFrom-Json -AsHashtable}catch{throw 'Invalid recovery state; refusing duplicate scan'}}
    if($state.slot -ne $slotId){$state=@{slot=$slotId;attempts=0;success=$false}}
    if($state.success -or $state.attempts -ge 2){ Write-Outcome 'SKIP: slot already recovered or retry budget exhausted'; exit 0 }
    # Coordinate this request with the watchdog and managed updates.
    $managedGuard=$null
    try {
        $managedGuard=[IO.File]::Open('D:\Docker\Maintenance\WUD-Custom-Updates\managed-update.lock','OpenOrCreate','ReadWrite','None')
    } catch [IO.IOException] { Write-Outcome 'DEFERRED: managed Docker operation owns recovery lock'; exit 0 }
    # For a failed scan, use only one POST per scheduled recovery trigger, at most two total.
    $secure=Import-Clixml -LiteralPath $tokenFile
    $token=[System.Net.NetworkCredential]::new('',$secure).Password
    # Verify the current WUD container before reserving a POST attempt.
    $cli='C:\Program Files\Docker\Docker\resources\bin\docker.exe'
    $si=[Diagnostics.ProcessStartInfo]::new($cli)
    $si.UseShellExecute=$false
    $si.CreateNoWindow=$true
    $si.RedirectStandardOutput=$true
    $si.RedirectStandardError=$true
    foreach($a in @('--context','desktop-linux','inspect','wud','--format','{{json .}}')){$si.ArgumentList.Add($a)}
    $p=[Diagnostics.Process]::Start($si)
    try {
        $out=$p.StandardOutput.ReadToEndAsync()
        $err=$p.StandardError.ReadToEndAsync()
        if(-not $p.WaitForExit(15000)){try{$p.Kill($true)}catch{};throw 'WUD inspect timed out; no retry reserved'}
        if(-not [Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($out,$err),3000)){throw 'WUD inspect output timed out'}
        if($p.ExitCode -ne 0){throw 'WUD unavailable; no retry reserved'}
        $inspect=$out.Result | ConvertFrom-Json
    } finally {$p.Dispose()}
    if(-not $inspect.State.Running -or $inspect.State.Health.Status -ne 'healthy'){throw 'WUD not healthy; no retry reserved'}
    $envs=@($inspect.Config.Env)
    foreach($r in @('HUB','GHCR','LSCR')){if($envs -cnotcontains "WUD_REGISTRY_${r}_PUBLIC_CONCURRENCY=1"){throw "Concurrency guard missing: $r"}}
    $state.attempts=[int]$state.attempts+1
    $state.started=(Get-Date).ToString('o')
    $state | ConvertTo-Json | Set-Content -LiteralPath "$stateFile.tmp" -Encoding UTF8
    Move-Item -LiteralPath "$stateFile.tmp" -Destination $stateFile -Force
    Write-Outcome "RECOVERY: attempt $($state.attempts)/2 for $slotId"
    $begin=Get-Date
    try {
        $response=Invoke-RestMethod -Uri 'http://127.0.0.1:4302/api/containers/watch' -Method Post -Headers @{Authorization="Bearer $token"} -TimeoutSec 180
    } finally { Remove-Variable token,secure -ErrorAction SilentlyContinue }
    $returned=@($response).Count
    $reporter=Join-Path $stateDir 'ReportCompletedWUDScan.ps1'
    $result=& $reporter -StartUtc $begin.ToUniversalTime().ToString('o') -ExpectedWatched $returned
    if($LASTEXITCODE -ne 0 -or !$result){throw 'Completed-scan result reporter failed'}
    $state.scanStartUtc=$begin.ToUniversalTime().ToString('o')
    $state.lastApiReturned=$returned
    $state.lastObservedErrors=[int]$result.errors
    $state.lastFinishedSummary=$true
    $state.lastQualityStatus=[string]$result.status
    $state.success=($result.pushed -eq $true -and [int]$result.watched -gt 0 -and
        $result.status -eq 'up' -and [int]$result.errors -ge 0 -and
        ([int]$result.errors * 2 -lt [int]$result.watched))
    Write-Outcome "COMPLETED: watched=$returned, errors=$($result.errors), quality=$($result.status), Kuma acknowledged=$($result.pushed)"
    $state | ConvertTo-Json | Set-Content -LiteralPath "$stateFile.tmp" -Encoding UTF8
    Move-Item -LiteralPath "$stateFile.tmp" -Destination $stateFile -Force
} catch {
    Write-Outcome 'FAILED: recovery worker terminated with an exception (details omitted from persistent log)'
    throw
} finally { if($null -ne $managedGuard){$managedGuard.Dispose()}; $lock.Dispose() }
