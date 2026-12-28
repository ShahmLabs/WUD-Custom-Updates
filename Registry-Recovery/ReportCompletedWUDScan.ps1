<#
.SYNOPSIS
Validate a completed WUD scan and publish its health.
.DESCRIPTION
Checks log evidence and reports registry quality to Kuma.
.EXAMPLE
Get-Help .\ReportCompletedWUDScan.ps1 -Full
.NOTES
Name: ReportCompletedWUDScan.ps1
Component: WUD registry recovery
Maintainer: HomeLab
Execution: Called by the recovery worker
Trigger: \HomeLab\Docker\WUD\RecoverRegistry at 04:20, 04:50, 16:20 and 16:50 local time
Parameters: StartUtc and ExpectedWatched
Dependencies: Windows Script Host, PowerShell 7, Docker Desktop, WUD and Kuma
Permissions: Interactive task owner with access to WUD state and Docker
Inputs: Scan time, expected watch count and WUD logs
Outputs: Scan result and heartbeat status
Logging: recovery-outcomes.log and windowless-last-output.log
ExitCodes: Zero on success or skip, nonzero on error
SideEffects: Checks log evidence and reports registry quality to Kuma.
Recovery: Inspect the last scan and recovery record before retrying. Preserve slot counters.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$StartUtc,
    [Parameter(Mandatory)][ValidateRange(1,10000)][int]$ExpectedWatched
)
$ErrorActionPreference='Stop'
$root='D:\Docker\Compose\wud'
$qualityFile=Join-Path $root 'event-watcher\state\registry-quality-url.txt'
$started=[datetimeoffset]::Parse($StartUtc,[cultureinfo]::InvariantCulture)
if ($started -gt [datetimeoffset]::UtcNow.AddMinutes(1) -or $started -lt [datetimeoffset]::UtcNow.AddHours(-3)) { throw 'Scan timestamp out of allowed range' }
$inspect=@(docker inspect wud | ConvertFrom-Json)[0]
if($LASTEXITCODE -ne 0 -or !$inspect -or $inspect.State.Status -ne 'running'){throw 'WUD is not running'}
$containerStart=[datetimeoffset]::Parse([string]$inspect.State.StartedAt,[cultureinfo]::InvariantCulture)
if($containerStart -gt $started){throw 'WUD restarted after recovery began; log evidence invalid'}
$since=$started.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
$logs=@(docker logs --timestamps wud --since $since 2>&1)
if($LASTEXITCODE -ne 0){throw 'Cannot read WUD logs'}
# One canonical error per container. The associated Failed-to-fetch warnings are NOT additional errors.
$errors=@($logs | Where-Object {$_ -match '\[watcher\.docker\.local\] Error when processing \('}).Count
$scanLogs=@($logs | Where-Object {$_ -match '\[watcher\.docker\.local\]' }).Count
if($errors -gt $ExpectedWatched){throw "Unreliable scan evidence: $errors errors for $ExpectedWatched containers"}
# Zero warning logs are valid after a completed synchronous API scan.
# API must return first. This reporter is called only after the synchronous scan POST has returned.
$status=if($errors*2 -lt $ExpectedWatched){'up'}else{'down'}
$url=(Get-Content -LiteralPath $qualityFile -Raw).Trim()
if($url -notmatch '^https?://[^\s]+/api/push/'){throw 'Invalid registry-quality push URL'}
$message=[uri]::EscapeDataString("WUD API scan: watched=$ExpectedWatched, failed=$errors, failure_pct=$([math]::Round(100*$errors/$ExpectedWatched,1))%, threshold=50%")
$separator=if($url.Contains('?')){'&'}else{'?'}
# WUD_LOCAL_KUMA_PUSH_V1: send to localhost INSIDE Kuma, bypassing Windows DNS.
# The secret push URL is transmitted via stdin, never command-line arguments or console output.
$target = "${url}${separator}status=$status&msg=$message"
$node = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('Y29uc3QgaHR0cCA9IHJlcXVpcmUoJ25vZGU6aHR0cCcpOwpsZXQgZGF0YT0nJzsKcHJvY2Vzcy5zdGRpbi5zZXRFbmNvZGluZygndXRmOCcpOwpwcm9jZXNzLnN0ZGluLm9uKCdkYXRhJywgYyA9PiBkYXRhICs9IGMpOwpwcm9jZXNzLnN0ZGluLm9uKCdlbmQnLCBhc3luYyAoKSA9PiB7CiAgdHJ5IHsKICAgIGNvbnN0IGlucHV0ID0gSlNPTi5wYXJzZShkYXRhKTsKICAgIGNvbnN0IHUgPSBuZXcgVVJMKGlucHV0LnVybCk7CiAgICBpZiAoIXUucGF0aG5hbWUuc3RhcnRzV2l0aCgnL2FwaS9wdXNoLycpKSB0aHJvdyBFcnJvcignaW52YWxpZCBwdXNoIHBhdGgnKTsKICAgIGNvbnN0IHBvcnRzID0gWy4uLm5ldyBTZXQoW3Byb2Nlc3MuZW52LlBPUlQsIHByb2Nlc3MuZW52LlVQVElNRV9LVU1BX1BPUlQsICczMDAxJywgJzQzMDEnXS5tYXAoTnVtYmVyKS5maWx0ZXIocCA9PiBwID4gMCAmJiBwIDwgNjU1MzYpKV07CiAgICBmb3IgKGNvbnN0IHBvcnQgb2YgcG9ydHMpIHsKICAgICAgdHJ5IHsKICAgICAgICBjb25zdCByZXN1bHQgPSBhd2FpdCBuZXcgUHJvbWlzZSgocmVzb2x2ZSwgcmVqZWN0KSA9PiB7CiAgICAgICAgICBjb25zdCByZXEgPSBodHRwLmdldCh7aG9zdDonMTI3LjAuMC4xJywgcG9ydCwgcGF0aDp1LnBhdGhuYW1lK3Uuc2VhcmNoLCB0aW1lb3V0OjQwMDB9LCByZXMgPT4gewogICAgICAgICAgICBsZXQgYm9keT0nJzsKICAgICAgICAgICAgcmVzLnNldEVuY29kaW5nKCd1dGY4Jyk7CiAgICAgICAgICAgIHJlcy5vbignZGF0YScsIHMgPT4gYm9keSArPSBzKTsKICAgICAgICAgICAgcmVzLm9uKCdlbmQnLCAoKSA9PiB7CiAgICAgICAgICAgICAgdHJ5IHsgcmVzb2x2ZSh7c3RhdHVzOnJlcy5zdGF0dXNDb2RlLCBib2R5OkpTT04ucGFyc2UoYm9keSl9KTsgfQogICAgICAgICAgICAgIGNhdGNoIChfKSB7cmVqZWN0KEVycm9yKCdub24tSlNPTiBLdW1hIHJlcGx5JykpO30KICAgICAgICAgICAgfSk7CiAgICAgICAgICB9KTsKICAgICAgICAgIHJlcS5vbigndGltZW91dCcsICgpID0+IHJlcS5kZXN0cm95KEVycm9yKCd0aW1lb3V0JykpKTsKICAgICAgICAgIHJlcS5vbignZXJyb3InLCByZWplY3QpOwogICAgICAgIH0pOwogICAgICAgIGlmIChyZXN1bHQuc3RhdHVzID09PSAyMDAgJiYgcmVzdWx0LmJvZHkgJiYgcmVzdWx0LmJvZHkub2sgPT09IHRydWUpIHsKICAgICAgICAgIHByb2Nlc3Muc3Rkb3V0LndyaXRlKEpTT04uc3RyaW5naWZ5KHtvazp0cnVlLCBwb3J0fSkpOwogICAgICAgICAgcmV0dXJuOwogICAgICAgIH0KICAgICAgICB0aHJvdyBFcnJvcignS3VtYSByZWplY3RlZCBoZWFydGJlYXQsIEhUVFAgJytyZXN1bHQuc3RhdHVzKTsKICAgICAgfSBjYXRjaCAoZSkgewogICAgICAgIGlmIChlLmNvZGUgPT09ICdFQ09OTlJFRlVTRUQnIHx8IGUuY29kZSA9PT0gJ0VIT1NUVU5SRUFDSCcgfHwgZS5tZXNzYWdlID09PSAndGltZW91dCcpIGNvbnRpbnVlOwogICAgICAgIHRocm93IGU7CiAgICAgIH0KICAgIH0KICAgIHRocm93IEVycm9yKCdObyByZWFjaGFibGUgS3VtYSBsb29wYmFjayBwb3J0Jyk7CiAgfSBjYXRjaCAoZSkgewogICAgcHJvY2Vzcy5zdGRlcnIud3JpdGUoJ0t1bWEgbG9jYWwgcHVzaCBmYWlsZWQ6ICcgKyBlLm1lc3NhZ2UgKyAnXG4nKTsKICAgIHByb2Nlc3MuZXhpdENvZGUgPSAyOwogIH0KfSk7'))
$inputJson = @{url=$target} | ConvertTo-Json -Compress
$raw = $inputJson | docker exec -i local-uptime-kuma node -e $node 2>&1
if ($LASTEXITCODE -ne 0) { throw "Local Kuma delivery failed (exit $LASTEXITCODE). $($raw -join ' ')" }
try { $reply = ($raw -join '') | ConvertFrom-Json -ErrorAction Stop }
catch { throw 'Kuma local delivery returned invalid acknowledgement' }
if(!$reply.ok){throw 'Kuma did not acknowledge registry-quality heartbeat'}
# WUD_EXECUTION_RECEIPT_V1: separate completed scan from registry-quality health.
# A completed scan can still have failed registry lookups.
$completionFile = Join-Path $root 'State\Registry-Recovery\scan-completion.json'
$completion = [ordered]@{
    startUtc = $started.ToUniversalTime().ToString('o')
    completedUtc = [datetimeoffset]::UtcNow.ToString('o')
    watched = $ExpectedWatched
    errors = $errors
    registryStatus = $status
    pushed = $true
    source = 'verified-api-scan'
}
$completionTemp = "$completionFile.tmp"
$completion | ConvertTo-Json -Compress | Set-Content -LiteralPath $completionTemp -Encoding utf8
Move-Item -LiteralPath $completionTemp -Destination $completionFile -Force
# WUD_QUALITY_SUCCESS_RECEIPT_V1: only acknowledge completed successful API scans.
# No push URL, token, or authorization details are stored.
if ($status -eq 'up') {
    $receiptFile = Join-Path $root 'State\Registry-Recovery\quality-last-success.json'
    $receipt = [ordered]@{
        startUtc = $started.ToUniversalTime().ToString('o')
        completedUtc = [datetimeoffset]::UtcNow.ToString('o')
        watched = $ExpectedWatched
        errors = $errors
        status = 'up'
        pushed = $true
    }
    $receiptTemp = "$receiptFile.tmp"
    $receipt | ConvertTo-Json -Compress | Set-Content -LiteralPath $receiptTemp -Encoding utf8
    Move-Item -LiteralPath $receiptTemp -Destination $receiptFile -Force
}
[pscustomobject]@{status=$status;watched=$ExpectedWatched;errors=$errors;pushed=$true}
