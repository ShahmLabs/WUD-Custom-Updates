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
$maintenance = 'D:\Docker\Maintenance\WUD-Custom-Updates'
$lockPath = Join-Path $maintenance 'managed-update.lock'
if ($ManagedLock.SafeFileHandle.IsClosed -or $ManagedLock.SafeFileHandle.IsInvalid -or -not $ManagedLock.CanRead -or -not $ManagedLock.CanWrite -or $ManagedLock.Name -ine $lockPath) {
    throw 'The actual shared managed-update lock must be held.'
}
. (Join-Path $PSScriptRoot 'WudConflicts.ps1')
$scopeName = Get-WudScope $Container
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
Assert-WudNoConflict $scopeName $Container
if ($scopeName -in 'AI','Shared' -or $Deployment) {
    $controller = @(Get-ScheduledTask -TaskName 'StartController' -TaskPath '\HomeLab\Applications\AWAC\' -ErrorAction Stop)
    if ($controller.Count -ne 1 -or $controller[0].State -ne 'Running' -or -not $controller[0].Settings.Enabled) {
        throw 'AWAC 104 persistent controller is not running.'
    }
    # The reviewed V15 guard verifies both drain markers, terminal AWAC ownership,
    # runtime pins, reservation database, pending updates, and live named-pipe status.
    $awacPython = 'C:\Program Files\HomeLab\AWAC\Runtime\Scripts\python.exe'
    if ((Get-FileHash -LiteralPath $awacPython -Algorithm SHA256).Hash -cne '4E67D9E9A3673AA7B6219F1280D5EC3F1B6C0D5BD98EA8688C72D0CB7582D664') { throw 'AWAC Python fingerprint drift.' }
    & $awacPython -I -B (Join-Path $PSScriptRoot 'Assert-AwacIdle.py') | Out-Host
    if ($LASTEXITCODE -ne 0) { throw 'AWAC readiness not established.' }
}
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
