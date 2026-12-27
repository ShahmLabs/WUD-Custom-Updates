#requires -Version 7.5
[CmdletBinding()]
param(
    [Parameter(Mandatory)][IO.FileStream]$ManagedLock,
    [Parameter(Mandatory)][string]$ExpectedPolicySHA256,
    [switch]$Deployment,
    [string]$ApprovalHash,
    [string]$Container,
    [bool]$Automatic = $false
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
function Test-ReviewedMobileHost($task) {
    if ($task.TaskName -cne 'StartMobileHost' -or $task.TaskPath -cne '\HomeLab\Applications\AWAC\' -or $task.State -ne 'Running') { return $false }
    $base = 'C:\Program Files\HomeLab\AWAC'
    $exe = "$base\Mobile\awac-mobile-host.exe"
    if (@($task.Actions).Count -ne 1 -or $task.Actions[0].Execute -ine $exe -or
        $task.Actions[0].Arguments -or $task.Actions[0].WorkingDirectory -ine "$base\Mobile" -or
        $task.Settings.MultipleInstances -ne 'IgnoreNew' -or $task.Settings.ExecutionTimeLimit -ne 'PT0S') { return $false }
    $running = @(Get-Process -Name awac-mobile-host -ErrorAction SilentlyContinue)
    if ($running.Count -ne 1 -or $running[0].Path -ine $exe) { return $false }
    $controller = Get-ScheduledTask -TaskPath '\HomeLab\Applications\AWAC\' -TaskName 'StartController' -ErrorAction Stop
    if ($controller.State -ne 'Running' -or @($controller.Actions).Count -ne 1 -or
        $controller.Actions[0].Execute -ine 'C:\Program Files\PowerShell\7\pwsh.exe' -or
        $controller.Actions[0].Arguments -cne '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\HomeLab\AWAC\Controller\Start-AWACController.ps1"') { return $false }
    $pins = @{
        'Mobile\awac-mobile-host.exe' = 'EBF834B0FAB8C270B973B9C3AA25EDBD295EFDC0AE0EBE483B5CE28EF7C2DB50'
        'Mobile\bridge.py' = 'C19B4DD1C04EC95A4AF078E9C2F45B4583055F480F347954022A0772076D55E7'
        'Controller\Start-AWACController.ps1' = '96670FAC8B1F24FC31CE325BE551A2771C53B7D52ED99657CC2F7FB463D175C8'
        'Controller\state\production_host_memory.py' = '7FAC6DA60BA35E4930183AE2F8535BE59C30AD48E9F51114F3680522C7B2F6C7'
        'Controller\state\native-residency\code-direct-27b-v1\residency_runtime.py' = '9B33243ADD2B3ECEA72DF7F2E68D0BA961A8B9F3CD95C104076F16C8F4FD791B'
        'Controller\state\native-residency\code-direct-27b-v1\residency_requests.py' = '08186829E0E91E5D5A605928509209B0E2D7A73120FD20DCE403052348FE1545'
    }
    foreach ($name in $pins.Keys) {
        if ((Get-FileHash -LiteralPath "$base\$name" -ErrorAction Stop).Hash -cnotin @($pins[$name])) { return $false }
    }
    return $true
}
$maintenance = 'D:\Docker\Maintenance\WUD-Custom-Updates'
$lockPath = Join-Path $maintenance 'managed-update.lock'
if ($ManagedLock.SafeFileHandle.IsClosed -or $ManagedLock.SafeFileHandle.IsInvalid -or -not $ManagedLock.CanRead -or -not $ManagedLock.CanWrite -or $ManagedLock.Name -ine $lockPath) {
    throw 'The actual shared managed-update lock must be held.'
}
$now = [datetimeoffset]::UtcNow.ToOffset([TimeSpan]::FromHours(3))
if ($now.Hour -in @(3,4,5,15,16,17) -or ($now.Hour -in @(2,14) -and $now.Minute -ge 50)) {
    throw 'Outside the guarded trial deployment window.'
}
$protectedPins = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'ProtectedPins.json') -Raw | ConvertFrom-Json -AsHashtable
foreach ($sourceName in $protectedPins.Keys) {
    if ((Get-FileHash -LiteralPath (Join-Path $maintenance $sourceName) -Algorithm SHA256).Hash -ine $protectedPins[$sourceName]) {
        throw "Protected production source changed: $sourceName"
    }
}
if ((Get-FileHash -LiteralPath (Join-Path $maintenance 'update-policy.json') -Algorithm SHA256).Hash -cne $ExpectedPolicySHA256) {
    throw 'Update policy changed during the trial.'
}
foreach ($marker in @('production-deployment-approved.json','deployment-blocked.json','manual-bridge\enabled.json')) {
    if (Test-Path -LiteralPath (Join-Path $maintenance $marker) -ErrorAction Stop) { throw "Production authorization or breaker present: $marker" }
}
$waitClock = [Diagnostics.Stopwatch]::StartNew()
while ($true) {
$controller = @(Get-ScheduledTask -TaskName 'StartController' -TaskPath '\HomeLab\Applications\AWAC\' -ErrorAction Stop)
if ($controller.Count -ne 1 -or $controller[0].State -ne 'Running' -or -not $controller[0].Settings.Enabled) {
    throw 'AWAC 104 persistent controller is not running.'
}
$active = @(Get-ScheduledTask -ErrorAction Stop | Where-Object {
    $_.State -in @('Running','Queued') -and
    -not (Test-ReviewedMobileHost $_) -and ($_.TaskName -match 'AWAC|HEVC|WUD.*(?:Coordinator|Recovery|Backup|Retention)|Docker Shared Network Guard|VHDX|FinalMaintenance' -or ($_.TaskPath + $_.TaskName) -match '^\\HomeLab\\(Applications\\AWAC\\|Media\\HEVC\\|Applications\\DynamicIslandStatus\\PublishAWACStatus$|Docker\\(WUD\\(CoordinateAutomaticUpdates|CoordinateManagedUpdates|MaintainRecoveryRetention|RecoverRegistry|MaintainDatabaseBackups|BackupDatabase)|Maintenance\\(CompactVirtualDisk|MaintainStorage)|Networking\\MaintainSharedNetwork)$)') -and
    -not ($_.TaskName -ceq 'StartController' -and $_.TaskPath -ceq '\HomeLab\Applications\AWAC\' -and $_.State -eq 'Running') -and
    -not ($env:WUD_V19_SCHEDULED_RUN -ceq '1' -and $_.TaskName -ceq 'CoordinateAutomaticUpdates' -and $_.TaskPath -ceq '\HomeLab\Docker\WUD\' -and $_.State -eq 'Running')
})
    if (!$active.Count -or $waitClock.Elapsed.TotalSeconds -ge 45) { break }
    Start-Sleep -Seconds 2
}
if ($active.Count) { throw ('Maintenance tasks active: ' + ($active.TaskName -join ', ')) }
# The reviewed V15 guard verifies both drain markers, terminal AWAC ownership,
# runtime pins, reservation database, pending updates, and live named-pipe status.
$awacPython = 'C:\Program Files\HomeLab\AWAC\Runtime\Scripts\python.exe'
if ((Get-FileHash -LiteralPath $awacPython -Algorithm SHA256).Hash -cne '4E67D9E9A3673AA7B6219F1280D5EC3F1B6C0D5BD98EA8688C72D0CB7582D664') { throw 'AWAC Python fingerprint drift.' }
& $awacPython -I -B (Join-Path $PSScriptRoot 'Assert-AwacIdle.py') | Out-Host
if ($LASTEXITCODE -ne 0) { throw 'AWAC readiness not established.' }
if ($Deployment) {
    if ($Container -cne 'open-webui' -or -not $Automatic) { throw 'Only the Open WebUI automatic authorization route is permitted.' }
    $scope = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'TrialScope.json') -Raw | ConvertFrom-Json -AsHashtable -DateKind String
    $approvalFile = Join-Path $PSScriptRoot 'trial-approval.json'
    $approval = Get-Content -LiteralPath $approvalFile -Raw | ConvertFrom-Json -AsHashtable -DateKind String
    if ($scope.ApprovalSHA256 -cne $ApprovalHash -or (Get-FileHash -LiteralPath $approvalFile -Algorithm SHA256).Hash -cne $ApprovalHash -or $scope.PolicySHA256 -cne $ExpectedPolicySHA256) { throw 'Trial authorization fingerprint mismatch.' }
    if ($approval.Schema -ne 1 -or $approval.Enabled -isnot [bool] -or -not $approval.Enabled -or $approval.AutomaticOpenWebUI -isnot [bool] -or -not $approval.AutomaticOpenWebUI -or $approval.ManualCandidates -isnot [array] -or $approval.ManualCandidates.Count -ne 0 -or $approval.AuthorizationId -cne $scope.AuthorizationId -or $approval.ExpiresUtc -cne $scope.ExpiresUtc) { throw 'Trial authorization scope mismatch.' }
    if ([datetimeoffset]::Parse([string]$approval.ExpiresUtc,[Globalization.CultureInfo]::InvariantCulture) -le [datetimeoffset]::UtcNow) { throw 'Trial authorization expired.' }
    Write-Host 'PASS: Open WebUI-only trial approval and AWAC readiness under dispatcher lock.'
} else {
    Write-Host 'PASS: guarded maintenance readiness under transaction locks.'
}
