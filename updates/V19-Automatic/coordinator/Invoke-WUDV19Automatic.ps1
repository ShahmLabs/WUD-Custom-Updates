#requires -Version 7.5
[CmdletBinding()]
param([switch]$Apply,[switch]$ConfirmNoConcurrentMaintenance,[switch]$ScheduledRun,[ValidatePattern('^[a-f0-9]{32}$')][string]$DashboardId)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$PSNativeCommandUseErrorActionPreference = $false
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
        'Mobile\awac-mobile-host.exe' = '860F29048F5C41C32F9A512F1896F0A6BE1B85E582FA989BA24BB53E1F21D98E'
        'Mobile\bridge.py' = 'C19B4DD1C04EC95A4AF078E9C2F45B4583055F480F347954022A0772076D55E7'
        'Controller\Start-AWACController.ps1' = '28EA4040902B17314D1BE5EFE06F1B7FACBC202114B004FFA72FA4F28AD01117'
        'Controller\state\production_host_memory.py' = '7FAC6DA60BA35E4930183AE2F8535BE59C30AD48E9F51114F3680522C7B2F6C7'
        'Controller\state\native-residency\code-direct-27b-v1\residency_runtime.py' = '21834281EB44F0EEC1871C481037D1452FF996B52753041A3CCAF2869BC1EBDF'
        'Controller\state\native-residency\code-direct-27b-v1\residency_requests.py' = 'CF8F62C71F6E8E4FFCD19FD459F2AA966EB78AB6B4F1340187A0290F35EDC80B'
    }
    foreach ($name in $pins.Keys) {
        if ((Get-FileHash -LiteralPath "$base\$name" -ErrorAction Stop).Hash -cnotin @($pins[$name])) { return $false }
    }
    return $true
}
$maintenance = 'D:\Docker\Maintenance\WUD-Custom-Updates'
$composeRoot = 'D:\Docker\Compose\wud'
$policyPath = Join-Path $maintenance 'update-policy.json'
$desktop = Join-Path $PSScriptRoot 'Reports'
$env:WUD_V19_SCHEDULED_RUN = '0'
$runnerLock = $null
if ($ScheduledRun) {
    $installed = 'D:\Docker\Maintenance\WUD-Custom-Updates\V19-Automatic'
    if ($PSScriptRoot -ine $installed -or -not $Apply -or -not $ConfirmNoConcurrentMaintenance) { throw 'Scheduled runner path or arguments mismatch.' }
    $ownTask = Get-ScheduledTask -TaskName 'CoordinateAutomaticUpdates' -TaskPath '\HomeLab\Docker\WUD\' -ErrorAction Stop
    $expectedArgs = '-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + (Join-Path $installed 'Invoke-WUDV19Automatic.ps1') + '" -ScheduledRun -Apply -ConfirmNoConcurrentMaintenance'
    if ($ownTask.State -ne 'Running' -or -not $ownTask.Settings.Enabled -or @($ownTask.Actions).Count -ne 1 -or $ownTask.Actions[0].Execute -ine 'C:\Program Files\Python313\pythonw.exe' -or (Get-FileHash -LiteralPath 'C:\Program Files\Python313\pythonw.exe').Hash -cne '9C1437A2E692E9EC9D8B9EB0FD8A6432F8376510AC81B174437AD6A216C2C84B' -or $ownTask.Actions[0].Arguments -cne ('-I -S -B -c "import sys,subprocess as s;sys.exit(s.call(sys.argv[1:],creationflags=s.CREATE_NO_WINDOW))" "C:\Program Files\PowerShell\7\pwsh.exe" ' + $expectedArgs)) { throw 'Scheduled task identity mismatch.' }
    $env:WUD_V19_SCHEDULED_RUN = '1'
    $desktop = Join-Path $installed 'Reports'
    if (-not (Test-Path -LiteralPath $desktop -PathType Container)) { throw 'Scheduled report directory missing.' }
}
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
$reportPath = Join-Path $desktop "WUD-V19-Automatic-$stamp.json"
$stageRoot = Join-Path $env:TEMP ('WUD-V19-Run-' + [guid]::NewGuid().ToString('N'))
$utf8 = [Text.UTF8Encoding]::new($false,$true)
. (Join-Path $PSScriptRoot 'V18Contract.ps1')
$report = [ordered]@{
    Schema=1; StartedUtc=[datetimeoffset]::UtcNow.ToString('o'); Apply=[bool]$Apply
    Status='PreflightPending'; ProductionApprovalPublished=$false; InstalledSourcesModified=$false
    ScheduledTasksModified=$false; ManualBridgeEnabled=$false; TrialOnly=(-not $ScheduledRun)
    AuthorizationId=$null; ApprovalSHA256=$null; ExpiresUtc=$null; CoordinatorExit=$null
    BeforeOpenWebUI=$null; AfterOpenWebUI=$null; Attempts=@(); NotificationEvidence=$null
    UnrelatedContainerChanges=@(); Error=$null; StageRemoved=$false
}
$heldLocks = [Collections.Generic.List[IO.FileStream]]::new()
$trialStarted = $false
$target = if ($ScheduledRun) { 'open-webui' } else { '' }
. (Join-Path $PSScriptRoot 'WudConflicts.ps1')
$protectedPins = $null
function Get-Sha256([string]$Path) { (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash }
function Write-Report {
    $temporary = "$reportPath.tmp"
    [IO.File]::WriteAllText($temporary,($report | ConvertTo-Json -Depth 30),$utf8)
    [IO.File]::Move($temporary,$reportPath,$true)
}
function Assert-Parser([string]$Path) {
    $parserTokens=$null; $parserErrors=$null
    $null=[Management.Automation.Language.Parser]::ParseFile($Path,[ref]$parserTokens,[ref]$parserErrors)
    if (@($parserErrors).Count) { throw "PowerShell parser failure in $Path : $($parserErrors[0].Message)" }
}
function Open-TransactionLock([string]$Path,[switch]$RecordConflict) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        try { return [IO.File]::Open($Path,'OpenOrCreate','ReadWrite','None') }
        catch [IO.IOException] {
            if (($_.Exception.HResult -band 0xffff) -notin @(32,33)) { throw }
            if (Get-Variable DashboardId -ValueOnly -ErrorAction SilentlyContinue) { throw 'Update lock busy' }
            if ($clock.Elapsed.TotalSeconds -ge 30) {
                $name = [IO.Path]::GetFileName($Path)
                if ($RecordConflict) { [IO.File]::WriteAllText((Join-Path $PSScriptRoot 'lock-conflict.txt'),$name) }
                throw "Maintenance tasks active: $name busy for 30 seconds"
            }
            Start-Sleep -Milliseconds 250
        }
    }
}
function Add-TransactionLock([string]$Source,[string]$Variable,[string]$Name) {
    $path = "(Join-Path `$root '$Name')"
    $original = "$Variable=[IO.File]::Open($path,'OpenOrCreate','ReadWrite','None')"
    $helper = 'function Open-TransactionLock {' + ${function:Open-TransactionLock}.ToString() + '}' + [char]10
    Replace-Exact $Source $original ($helper + "$Variable=Open-TransactionLock $path -RecordConflict") 1
}
function Close-TransactionLocks {
    for ($index=$heldLocks.Count-1; $index -ge 0; $index--) { $heldLocks[$index].Dispose() }
    $heldLocks.Clear()
}
function Invoke-WudDocker([string[]]$Arguments) {
    $result = & docker.exe --context desktop-linux @Arguments
    if ($LASTEXITCODE -ne 0) { throw "Docker failed: $($Arguments[0])" }
    $result
}
function Get-ContainerInfo([string]$Name) {
    $parsed = ConvertFrom-Json -InputObject ((Invoke-WudDocker @('container','inspect',$Name))-join "`n") -AsHashtable -NoEnumerate -DateKind String
    if ($parsed -isnot [array] -or $parsed.Count -ne 1) { throw "Unexpected container inspect: $Name" }
    $parsed[0]
}
function Get-OpenWebUISummary {
    $containerInfo = Get-ContainerInfo 'open-webui'
    [ordered]@{Id=$containerInfo.Id;ImageId=$containerInfo.Image;ImageReference=$containerInfo.Config.Image;Health=$containerInfo.State.Health.Status;State=$containerInfo.State.Status}
}
function Get-UnrelatedIdentities {
    @(Invoke-WudDocker @('ps','-a','--no-trunc','--format','{{.Names}} {{.ID}}') | Where-Object { $_ -notmatch '^open-webui ' } | Sort-Object)
}
function Assert-ProtectedSources {
    foreach ($sourceName in $protectedPins.Keys) {
        if ((Get-Sha256 (Join-Path $maintenance $sourceName)) -ine $protectedPins[$sourceName]) { throw "Protected source drift: $sourceName" }
    }
}
function Replace-Exact([string]$Source,[string]$Needle,[string]$Replacement,[int]$ExpectedCount) {
    $count = [regex]::Matches($Source,[regex]::Escape($Needle)).Count
    if ($count -ne $ExpectedCount) { throw "Unexpected source anchor count: $count (expected $ExpectedCount)" }
    $Source.Replace($Needle,$Replacement)
}
function Save-StageText([string]$Name,[string]$Content) {
    [IO.File]::WriteAllText((Join-Path $stageRoot $Name),$Content,$utf8)
}
function Assert-Context {
    if ($env:DOCKER_HOST -or ($env:DOCKER_CONTEXT -and $env:DOCKER_CONTEXT -cne 'desktop-linux')) { throw 'Docker environment override conflicts with the reviewed context.' }
    $current = (& docker.exe context show | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or $current -cne 'desktop-linux') { throw 'The protected coordinator uses the default Docker context; expected desktop-linux.' }
    $defaultEngine = (& docker.exe info --format '{{.ID}}' | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or -not $defaultEngine) { throw 'Default Docker engine unavailable.' }
    $explicitEngine = ((Invoke-WudDocker @('info','--format','{{.ID}}')) -join '').Trim()
    if ($defaultEngine -cne $explicitEngine) { throw 'Default and explicit Docker engines differ.' }
}
function Assert-Integrity {
    $guardPath = Join-Path $composeRoot 'Check-WUD-DeploymentIntegrity.ps1'
    if ((Get-Sha256 $guardPath) -cne 'BC54D0FB28819FF32368A4AB18211ECC0FAE52C66D95074A6D2CD8C0AFBDF9FD') { throw 'Integrity guard source drift.' }
    & (Join-Path $PSHOME 'pwsh.exe') -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $guardPath -ReadOnly | Out-Host
    if ($LASTEXITCODE -ne 0) { throw 'Deployment integrity guard rejected current state.' }
}
function Assert-WudRuntime {
    $wudInfo = Get-ContainerInfo 'wud'
    $expectedTag = 'local/wud-managed:v15-local-registry-41d67cb7c8cb'
    if ($wudInfo.State.Status -cne 'running' -or $wudInfo.State.Health.Status -cne 'healthy' -or $wudInfo.Config.Image -cne $expectedTag) { throw 'Healthy deployed V15 WUD runtime not found.' }
    $tagId = ((Invoke-WudDocker @('image','inspect',$expectedTag,'--format','{{.Id}}')) -join '').Trim()
    if ($tagId -cne $wudInfo.Image -or $tagId -cnotmatch '^sha256:[a-f0-9]{64}$') { throw 'V15 immutable image identity mismatch.' }
    $ledger = Get-Content -LiteralPath (Join-Path $maintenance 'local-image-provenance.json') -Raw | ConvertFrom-Json -AsHashtable -DateKind String
    $wudRows = @($ledger.Images | Where-Object Container -CEQ 'wud')
    if ($ledger.Schema -ne 1 -or $wudRows.Count -ne 1 -or $wudRows[0].ImageId -cne $wudInfo.Image -or $wudRows[0].Status -cne 'VerifiedRuntimeFiles' -or $wudRows[0].UpdateAuthorized -isnot [bool] -or $wudRows[0].UpdateAuthorized) { throw 'V15 provenance ledger mismatch.' }
    $runtimePins = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'RuntimePins.json') -Raw | ConvertFrom-Json -AsHashtable
    foreach ($runtimePath in $runtimePins.Keys) {
        $actual = (((Invoke-WudDocker @('exec','wud','sha256sum',$runtimePath))-join '') -split '\s+')[0]
        if ($actual -cne $runtimePins[$runtimePath]) { throw "V15 runtime fingerprint drift: $runtimePath" }
    }
    $report.WudImageId = $wudInfo.Image
    Write-Host 'PASS: V15 runtime, immutable image and provenance.'
}
function Assert-Policy {
    $policyRows = ConvertFrom-Json -InputObject (Get-Content -LiteralPath $policyPath -Raw) -AsHashtable -NoEnumerate -DateKind String
    $expectedNames = @(Get-Content -LiteralPath (Join-Path $PSScriptRoot 'ExpectedPolicyNames.json') -Raw | ConvertFrom-Json)
    if ($policyRows -isnot [array] -or $policyRows.Count -ne $expectedNames.Count -or @($policyRows.Container | Sort-Object -Unique).Count -ne $expectedNames.Count -or @(Compare-Object ($expectedNames | Sort-Object) ($policyRows.Container | Sort-Object)).Count) { throw 'Update policy inventory changed; review required.' }
    $automaticRows = @($policyRows | Where-Object { [string]$_.Mode -match '(?i)automatic' })
    if ($automaticRows.Count -ne 1 -or $automaticRows[0].Container -cne 'open-webui' -or $automaticRows[0].Mode -cne 'AutomaticRequestedNotEnabled' -or $automaticRows[0].Source -cne 'ghcr.io/open-webui/open-webui:main') { throw 'Expected Open WebUI-only automatic policy missing.' }
    $webui = Get-ContainerInfo 'open-webui'
    if ($webui.State.Status -cne 'running' -or $webui.State.Health.Status -cne 'healthy' -or $webui.Config.Image -cnotmatch '^ghcr\.io/open-webui/open-webui(?::main|@sha256:[a-f0-9]{64})$') { throw 'Open WebUI image reference or health is unexpected.' }
    $dataMount = @($webui.Mounts | Where-Object Destination -CEQ '/app/backend/data')
    # Match the protected dispatcher's own strict mount requirement; do not normalize an unreviewed alias.
    if ($dataMount.Count -ne 1 -or $dataMount[0].Type -cne 'bind' -or -not $dataMount[0].RW -or [IO.Path]::GetFullPath([string]$dataMount[0].Source) -ine [IO.Path]::GetFullPath('D:\Docker\Volumes\open-webui')) { throw 'Open WebUI data mount would fail the protected dispatcher check.' }
    if (-not (Test-Path -LiteralPath 'D:\Docker\Volumes\open-webui' -PathType Container)) { throw 'Open WebUI recovery source directory missing.' }
    $task = @(Get-ScheduledTask -TaskName 'CoordinateManagedUpdates' -TaskPath '\HomeLab\Docker\WUD\' -ErrorAction Stop)
    if ($task.Count -ne 1 -or -not $task[0].Settings.Enabled -or $task[0].State -ne 'Ready') { throw 'Existing scheduled coordinator is not enabled and idle.' }
    Write-Host 'PASS: Open WebUI-only policy, healthy service, recovery mount, and idle coordinator.'
}
function New-GuardedTrialSources([string]$PolicySHA256) {
    New-Item -ItemType Directory -Path $stageRoot | Out-Null
    foreach ($fileName in @('ProtectedPins.json','Assert-AwacIdle.py','Assert-WUDV16Readiness.ps1','WudConflicts.ps1','V18Contract.ps1','V18Inputs.json','V19Baseline.json')) {
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot $fileName) -Destination (Join-Path $stageRoot $fileName)
    }
    $coordinatorText = [IO.File]::ReadAllText((Join-Path $maintenance 'Invoke-WUD-ProductionCoordinator.ps1'),$utf8)
    $dispatcherText = [IO.File]::ReadAllText((Join-Path $maintenance 'Invoke-WUDManagedUpdates.ps1'),$utf8)
    $dispatcherText = Replace-Exact $dispatcherText 'function Invoke-ManagedDocker([string[]]$a){' 'function Invoke-ManagedDockerOnce([string[]]$a){' 1
    $errorAnchor = 'if($proc.ExitCode -ne 0){throw "Docker command failed: $($a[0]) $($a[1]) (exit $($proc.ExitCode))"}'
    $errorReplacement = @'
if($proc.ExitCode -ne 0){
   if($a.Count -ge 4 -and $a[0] -ceq 'buildx' -and $a[1] -ceq 'imagetools' -and $a[2] -ceq 'inspect'){
    throw "Docker registry command failed (exit $($proc.ExitCode)): $($stderr.Result)"
   }
   throw "Docker command failed: $($a[0]) $($a[1]) (exit $($proc.ExitCode))"
  }
'@
    $dispatcherText = Replace-Exact $dispatcherText $errorAnchor $errorReplacement 1
    $wrapperAnchor = 'function Get-ManagedDockerJson([string[]]$a)'
    $wrapper = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'RegistryRetry.ps1'),$utf8)
    $dispatcherText = Replace-Exact $dispatcherText $wrapperAnchor ($wrapper+"`n"+$wrapperAnchor) 1
    # Replace only the two known coordinator authorization reads and the one dispatcher read.
    $coordinatorText = Replace-Exact $coordinatorText 'Join-Path $root ''production-deployment-approved.json''' 'Join-Path $PSScriptRoot ''trial-approval.json''' 2
    $dispatcherText = Replace-Exact $dispatcherText 'Join-Path $root ''production-deployment-approved.json''' 'Join-Path $PSScriptRoot ''trial-approval.json''' 1
    $coordinatorText = Replace-Exact $coordinatorText '$dispatcher=Join-Path $root ''Invoke-WUDManagedUpdates.ps1''' '$dispatcher=Join-Path $PSScriptRoot ''Invoke-WUDManagedUpdates-GuardedTrial.ps1''' 1
    $coordinatorGuard = @'
$ErrorActionPreference='Stop'
if ($Action -cne 'Scheduled') { throw 'Only the supervised Scheduled trial is permitted.' }
$scanStarted = [datetime]::UtcNow
'@
    # A planned WhisperSubs hold can finish a no-update scan, never authorize deployment.
    $reconcile = @'
try {
    & (Join-Path $root 'Invoke-WUD-Reconciliation.ps1') -CoordinatorOwnsLock
} catch {
    . (Join-Path $PSScriptRoot 'WudConflicts.ps1')
    if (!(Test-WhisperStandby $root $scanStarted $_.Exception.Message)) { throw }
    $plan = @(GetPlan)
    if (!(Test-CurrentWebUI $plan)) { throw }
    Write-Host 'Open WebUI is current. Verified WhisperSubs standby. No deployment.'
    return
}
'@
    $coordinatorText = Replace-Exact $coordinatorText '& (Join-Path $root ''Invoke-WUD-Reconciliation.ps1'') -CoordinatorOwnsLock' $reconcile 1
    $dispatcherGuard = @'
$ErrorActionPreference='Stop'
if ($Action -notin @('Scan','Preflight','Deploy') -or ($Action -ne 'Scan' -and $Container -cne 'open-webui')) { throw 'Only Open WebUI trial operations are permitted.' }
'@
    $coordinatorText = Replace-Exact $coordinatorText '$ErrorActionPreference=''Stop''' $coordinatorGuard 1
    $dispatcherText = Replace-Exact $dispatcherText '$ErrorActionPreference=''Stop''' $dispatcherGuard 1
    # The dispatcher holds the actual production managed-update.lock here. Recheck twice,
    # including immediately before reserving the durable attempt and creating the breaker.
    $gate = @'
 & (Join-Path $PSScriptRoot 'Assert-WUDV16Readiness.ps1') -ManagedLock $lock -ExpectedPolicySHA256 '__POLICY_SHA256__' -Deployment -ApprovalHash $approvalHash -Container $Container -Automatic ([bool]$automatic)
'@
    $gate = $gate.Replace('__POLICY_SHA256__',$PolicySHA256)
    $retryAnchor = 'Assert-ManagedRetryAllowed $Container $new.Id $approvalHash ([bool]$automatic)'
    $reserveAnchor = 'Reserve-ManagedAttempt $Container $CandidateImage $new.Id $approvalHash (Join-Path $dir ''receipt.json'')'
    $dispatcherText = Replace-Exact $dispatcherText $retryAnchor ($retryAnchor+"`n"+$gate) 1
    $dispatcherText = Replace-Exact $dispatcherText $reserveAnchor ($gate+"`n "+$reserveAnchor) 1
    # Keep exact resource and health contracts on both preflight and post-deployment paths.
    $contractLoad = @'
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'V18Contract.ps1')
'@
    $dispatcherText = Replace-Exact $dispatcherText '$ErrorActionPreference=''Stop''' $contractLoad 1
    $oldAnchor = '$old=Get-ManagedContainerInspect $Container'
    $dispatcherText = Replace-Exact $dispatcherText $oldAnchor ($oldAnchor+"`n Assert-V18CanonicalInputs`n Assert-V18LiveContract `$old") 1
    $healthAnchor = "if(-not `$svc.healthcheck){throw 'Explicit Compose healthcheck required'}"
    $dispatcherText = Replace-Exact $dispatcherText $healthAnchor ($healthAnchor+"`n Assert-V18ComposeContract `$svc -RequireHealth`n Assert-V18HealthTest `$new.Config.Healthcheck.Test") 1
    $verifyAnchor = 'if($c.State.Health.Status -ne ''healthy''){continue}'
    $dispatcherText = Replace-Exact $dispatcherText $verifyAnchor ($verifyAnchor+"`n   Assert-V18LiveContract `$c") 1
    $pullAnchor = " & docker.exe pull `$candidate`n if(`$LASTEXITCODE -ne 0){throw 'Immutable image pull failed'}"
    # Original archived source uses CRLF on some hosts; normalize only this comparison.
    $coordinatorText = $coordinatorText.Replace("`r`n","`n")
    $coordinatorText = Replace-Exact $coordinatorText $pullAnchor ' Invoke-V19ImmutablePull $candidate' 1
    $pullFunctions = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'ImmutablePull.ps1'),$utf8)
    $retryFunctions = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'RegistryRetry.ps1'),$utf8)
    $coordinatorText = Replace-Exact $coordinatorText 'function Prepare([string]$name,[string]$candidate){' ($retryFunctions+"`n"+$pullFunctions+"`n"+'function Prepare([string]$name,[string]$candidate){') 1
    # The preflight releases its locks before these child processes start.
    $coordinatorText = Add-TransactionLock $coordinatorText '$runLock' 'coordinator.lock'
    $dispatcherText = Add-TransactionLock $dispatcherText '$lock' 'managed-update.lock'
    Save-StageText 'Invoke-WUD-ProductionCoordinator-GuardedTrial.ps1' $coordinatorText
    Save-StageText 'Window.py' ([IO.File]::ReadAllText("$PSScriptRoot\Window.py"))
    $dispatcherText = Add-WindowHooks $dispatcherText
    Save-StageText 'Invoke-WUDManagedUpdates-GuardedTrial.ps1' $dispatcherText
    foreach ($scriptFile in Get-ChildItem -LiteralPath $stageRoot -Filter '*.ps1' -File) { Assert-Parser $scriptFile.FullName }
    $report.StagedSources = [ordered]@{
        CoordinatorSHA256=Get-Sha256 (Join-Path $stageRoot 'Invoke-WUD-ProductionCoordinator-GuardedTrial.ps1')
        DispatcherSHA256=Get-Sha256 (Join-Path $stageRoot 'Invoke-WUDManagedUpdates-GuardedTrial.ps1')
        ReadinessSHA256=Get-Sha256 (Join-Path $stageRoot 'Assert-WUDV16Readiness.ps1')
    }
    Write-Host 'PASS: exact-source guarded trial transformations and PowerShell parser.'
}
# Included in the pinned runner. Resolve the policy channel again for each signed click.
# Included in the pinned runner. Resolve the policy channel again for each signed click.
function Test-AiRelease {
    (Get-FileHash 'C:\Program Files\HomeLab\AWAC\Controller\Start-AWACController.ps1').Hash -ceq '28EA4040902B17314D1BE5EFE06F1B7FACBC202114B004FFA72FA4F28AD01117'
}
function Read-DashboardRequest($repos) {
    $bridge = Join-Path $maintenance 'manual-bridge'
    $worker = [IO.File]::ReadAllText("$bridge\Invoke-ManagedRequest.ps1")
    $first = $worker.IndexOf('function Test-ApprovedPlatformDigest')
    . ([scriptblock]::Create($worker.Substring($first,$worker.IndexOf('if($SelfTest)')-$first)))
    $key = [Convert]::FromHexString((Get-Content "$bridge\key\secret" -Raw).Trim())
    $claim = "$bridge\claims\$DashboardId.wud"
    return Read-Request (Get-Content -LiteralPath $claim -Raw | ConvertFrom-Json -AsHashtable) $key $DashboardId
}

function Get-DashboardCandidate($repos) {
    $r = $dashboardRequest
    if (!$repos.Contains($r.container) -or ([datetimeoffset]::UtcNow - [datetimeoffset]$r.created).TotalMinutes -gt 15) {
        throw 'Dashboard target unavailable or preflight exceeded the deployment window'
    }
    $bridge = Join-Path $maintenance 'manual-bridge'
    $worker = [IO.File]::ReadAllText("$bridge\Invoke-ManagedRequest.ps1")
    $first = $worker.IndexOf('function Test-ApprovedPlatformDigest')
    . ([scriptblock]::Create($worker.Substring($first,$worker.IndexOf('if($SelfTest)')-$first)))
    if ($r.container -in 'ollama','ollama-cpu','open-webui' -and !(Test-AiRelease)) {throw 'AI updates staged pending controller review'}
    $live = Get-ContainerInfo $r.container
    if ($live.Id -cne $r.containerId -or $live.State.Health.Status -cne 'healthy') { throw 'Container changed or unhealthy' }
    $repo = $repos[$r.container]
    $channel = if ($manual.Contains($r.container)) { ':'+$manual[$r.container].tag } elseif ($r.container -ceq 'open-webui') {':main'} else {':latest'}
    if ($r.container -ceq 'local-nginx-proxy-manager') {
        $current = $live.Config.Image.Split('@')[0].Split(':')[-1]
        if ($current -cnotmatch '^2\.\d+\.\d+$') {throw 'Unrecognised proxy channel'}
        if ($r.kind -ceq 'tag') {
            if ($r.remote -cnotmatch '^2\.\d+\.\d+$' -or [version]$r.remote -le [version]$current) {throw 'Unsupported proxy migration'}
            $current = $r.remote
        }
        $channel = ':'+$current
    }
    if ($r.kind -ceq 'tag' -and $manual.Contains($r.container) -and $r.remote -cne $channel.Substring(1)) { throw 'Release line change requires a migration' }
    function Resolve-Index($tag) {
        $digests = @(Read-Registry ($repo+$tag) | Where-Object {$_ -cmatch '^Digest:\s+sha256:[a-f0-9]{64}\s*$'} | ForEach-Object {($_ -split '\s+')[1]})
        if ($digests.Count -ne 1) { throw 'Ambiguous registry digest' }
        return $digests[0]
    }
    $digest = Resolve-Index $channel
    if ($r.kind -ceq 'tag') {
        if ((Resolve-Index (':'+$r.remote)) -cne $digest) { throw 'Tag differs from policy channel' }
    } elseif ($r.remote -cne $digest) {
        $index = (Read-Registry ($repo+'@'+$digest) -Raw) -join [char]10 | ConvertFrom-Json
        if (!(Test-ApprovedPlatformDigest $digest $r.remote $index)) { throw 'Digest differs from policy channel' }
    }
    $script:dashboardContainerId = $r.containerId
    return [pscustomobject]@{Container=$r.container;Source=$repo+$channel;Health='healthy';Status='DigestChangedReview';RemoteDigest=$digest}
}

function Add-WindowHooks($source) {
    $before = @'
 if ($Container -eq 'open-webui' -and !(Test-Path "$PSScriptRoot\media-kuma.json")) {
    Copy-Item (Join-Path $root 'kuma-verification-policy.json') "$PSScriptRoot\media-kuma.json"
 }
 function Set-Window([int]$id) {
    $answer = & 'C:\Program Files\HomeLab\AWAC\Runtime\Scripts\python.exe' -I -B "$PSScriptRoot\Window.py" $Container $id
    if ($LASTEXITCODE) {throw 'Kuma maintenance operation failed'}
    if (!$id -and $answer -notmatch '^[1-9][0-9]*$') {throw 'Missing maintenance ID'}
    return [int]$answer
 }
 $window = Set-Window 0
'@
    $anchor = 'Reserve-ManagedAttempt $Container $CandidateImage $new.Id $approvalHash (Join-Path $dir ''receipt.json'')'
    $source = Replace-Exact $source $anchor ($before+[char]10+$anchor) 1
    $source = Replace-Exact $source 'Send-ManagedKumaPush $Container;Wait-ManagedKuma $Container $candidateBaseline' '$window=Set-Window $window;$candidateBaseline=@(Get-ManagedKumaRows $Container);Send-ManagedKumaPush $Container;Wait-ManagedKuma $Container $candidateBaseline' 1
    $source = Replace-Exact $source '$rollbackBaseline=@(Get-ManagedKumaRows $Container)' 'if($window){$window=Set-Window $window};$rollbackBaseline=@(Get-ManagedKumaRows $Container)' 1
    return Replace-Exact $source '}finally{$lock.Dispose()}' '}finally{try{if(Get-Variable window -Scope Script -ValueOnly -ErrorAction SilentlyContinue){$null=Set-Window $window}}finally{$lock.Dispose()}}' 1
}

# Embedded in the pinned V19 runner. Reuse its transaction locks, private stage and scan.
function Get-MediaTargets {
    return [ordered]@{
        'local-prowlarr' = 'lscr.io/linuxserver/prowlarr'
        'local-sonarr' = 'lscr.io/linuxserver/sonarr'
        'local-radarr' = 'lscr.io/linuxserver/radarr'
        'local-lidarr' = 'lscr.io/linuxserver/lidarr'
        'local-audiobookshelf' = 'ghcr.io/advplyr/audiobookshelf'
        'kavita' = 'ghcr.io/kareadita/kavita'
        'qbittorrent' = 'lscr.io/linuxserver/qbittorrent'
    }
}

function Invoke-MediaUpdates {
    $targets = Get-MediaTargets
    $report.Media = [ordered]@{}
    foreach ($path in @('manual-bridge\worker.lock','coordinator.lock')) {
        $heldLocks.Add((Open-TransactionLock (Join-Path $maintenance $path)))
    }
    Assert-ProtectedSources
    Assert-Context
    $monitorPath = Join-Path $maintenance 'kuma-verification-policy.json'
    if ((Get-Sha256 $monitorPath) -cne '3D0B56D61B59B1AE92672FC9DDA12817760C53FBD68B08965C7E0509564A55A2') { throw 'Kuma policy changed' }
    $monitors = Get-Content $monitorPath -Raw | ConvertFrom-Json -AsHashtable
    $monitors['local-radarr'] = @{Monitors=@(67,21,22);RecoveryTimeoutSeconds=840}
    $monitors['local-lidarr'] = @{Monitors=@(102,103);RecoveryTimeoutSeconds=840}
    $monitors['local-audiobookshelf'] = @{Monitors=@(104,105);RecoveryTimeoutSeconds=840}
    $monitors['kavita'] = @{Monitors=@(106,107);RecoveryTimeoutSeconds=840}
    Save-StageText 'media-kuma.json' ($monitors | ConvertTo-Json -Depth 5)
    $dispatcher = [IO.File]::ReadAllText((Join-Path $maintenance 'Invoke-WUDManagedUpdates.ps1'))
    $mapping = @'
$safeTargets=@{
 'local-audiobookshelf'=@{Path='D:\Docker\Volumes\audiobookshelf';Mount='/config';Url='https://audiobookshelf.lab.home.arpa/healthcheck';Codes=@('200')}
 'local-radarr'=@{Path='D:\Docker\Volumes\radarr';Mount='/config';Url='https://radarr.lab.home.arpa';Codes=@('200','302','401','403')}
 'local-lidarr'=@{Path='D:\Docker\Volumes\lidarr';Mount='/config';Url='https://lidarr.lab.home.arpa';Codes=@('200','302','401','403')}
 'kavita'=@{Path='D:\Docker\Volumes\kavita';Mount='/kavita/config';Url='https://kavita.lab.home.arpa';Codes=@('200','302')}
'@
    $dispatcher = Replace-Exact $dispatcher '$safeTargets=@{' $mapping 1
    $mountGuard = @'
 $expectedPath = $t.Path
 if ($name -eq 'local-audiobookshelf') {
    $expectedPath = Join-Path $t.Path 'config'
    $metadata = @($c.Mounts | Where-Object Destination -CEQ '/metadata')
    $children = @(Get-ChildItem -LiteralPath $t.Path -Force)
    if ($children.Count -ne 2 -or $metadata.Count -ne 1 -or !$metadata[0].RW -or $metadata[0].Type -ne 'bind' -or
        $metadata[0].Source -ine (Join-Path $t.Path 'metadata')) { throw 'Audiobookshelf data layout changed' }
 }
 if($m.Count -ne 1 -or $m[0].Type -ne 'bind' -or -not $m[0].RW -or [IO.Path]::GetFullPath($m[0].Source) -ne [IO.Path]::GetFullPath($expectedPath)){throw 'Application mount mismatch'}
'@
    $dispatcher = Replace-Exact $dispatcher ' if($m.Count -ne 1 -or $m[0].Type -ne ''bind'' -or -not $m[0].RW -or [IO.Path]::GetFullPath($m[0].Source) -ne [IO.Path]::GetFullPath($t.Path)){throw ''Application mount mismatch''}' $mountGuard 1
    $dispatcher = Replace-Exact $dispatcher 'if($name -in @(''local-sonarr'',''local-prowlarr''))' 'if($name -in @(''local-sonarr'',''local-prowlarr'',''local-radarr'',''local-lidarr''))' 1
    $dispatcher = Replace-Exact $dispatcher 'if($name -eq ''local-sonarr'')' 'if($name -in @(''local-sonarr'',''local-radarr''))' 1
    $dispatcher = Replace-Exact $dispatcher 'Join-Path $root ''kuma-verification-policy.json''' 'Join-Path $PSScriptRoot ''media-kuma.json''' 3
    $dispatcher = Replace-Exact $dispatcher 'Join-Path $root ''production-deployment-approved.json''' 'Join-Path $PSScriptRoot ''media-approval.json''' 1
    # Keep additional services out of the legacy journal whose parser accepts only four names.
    $journal = Join-Path $maintenance 'media-attempt-journal'
    if ([IO.Directory]::CreateDirectory($journal).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Invalid media journal' }
    $dispatcher = Replace-Exact $dispatcher '$j.Container -notin @(''local-sonarr'',''local-prowlarr'',''qbittorrent'',''open-webui'')' '(!$safeTargets.ContainsKey($j.Container))' 1
    $dispatcher = Replace-Exact $dispatcher 'foreach($f in Get-ChildItem -LiteralPath $journal -File -Force)' 'foreach($f in Get-ChildItem -LiteralPath @($journal,(Join-Path $root ''media-attempt-journal'')) -File -Force)' 1
    $dispatcher = Replace-Exact $dispatcher '$file=Join-Path (Join-Path $root ''attempt-journal'')' '$file=Join-Path (Join-Path $root $(if($name -in ''local-radarr'',''local-lidarr'',''local-audiobookshelf'',''kavita''){''media-attempt-journal''}else{''attempt-journal''}))' 1
    $dispatcher = Add-WindowHooks $dispatcher
    $gate = @'
 if ('__LIVE__' -and $old.Id -cne '__LIVE__') {throw 'Dashboard target changed'}
 if ($approvalHash -cne '__HASH__' -or $approval.ManualCandidates.Count -ne 1 -or $approval.ManualCandidates[0].Container -cne $Container -or $approval.ManualCandidates[0].CandidateImage -cne $CandidateImage -or $expiry -le [datetimeoffset]::UtcNow) {throw 'Expired or mismatched media candidate'}
 & (Join-Path $PSScriptRoot 'Assert-WUDV16Readiness.ps1') -ManagedLock $lock -ExpectedPolicySHA256 '__POLICY__' -Container $Container
 $idle = Join-Path $root 'Assert-MediaWorkloadIdle.ps1'
 if ((Get-FileHash $idle).Hash -cne 'D169B6024EF7722D817BD604361A93836991B5DAD85D54EB979273C3FC317076') {throw 'Workload check changed'}
 & $idle -Service $Container
 if ($expiry -le [datetimeoffset]::UtcNow -or (Get-ManagedContainerInspect $Container).Id -cne $old.Id) {throw 'Media approval expired or service changed during readiness'}
'@
    $reserve = 'Reserve-ManagedAttempt $Container $CandidateImage $new.Id $approvalHash (Join-Path $dir ''receipt.json'')'
    $dispatcher = Replace-Exact $dispatcher $reserve ($gate.Replace('__POLICY__',$policyHash)+[char]10+$reserve) 1
    $dispatcher = Replace-Exact $dispatcher '$lock=[IO.File]::Open((Join-Path $root ''managed-update.lock''),''OpenOrCreate'',''ReadWrite'',''None'')' ('function Open-TransactionLock {' + ${function:Open-TransactionLock}.ToString() + '}' + [char]10 + '$lock=Open-TransactionLock (Join-Path $root ''managed-update.lock'')') 1
    $scan = Join-Path $maintenance 'registry-status.json'
    $identity = ''
    if ($DashboardId) {
        $targets['open-webui'] = 'ghcr.io/open-webui/open-webui'
        $manual = Get-Content "$PSScriptRoot\Manual.json" -Raw | ConvertFrom-Json -AsHashtable
        foreach ($entry in $manual.Keys) { $targets[$entry]=$manual[$entry].repo }
        $inventory = Get-DashboardCandidate $targets
        $identity = $script:dashboardContainerId
        $targets = @{$inventory.Container=$targets[$inventory.Container]}
    } else {
        if ((Get-Item $scan).LastWriteTimeUtc -lt [datetime]::UtcNow.AddHours(-2)) {throw 'Stale media inventory'}
        $inventory = Get-Content $scan -Raw | ConvertFrom-Json
    }
    . (Join-Path $PSScriptRoot 'RegistryRetry.ps1')
    $pull = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'ImmutablePull.ps1'))
    $pull = Replace-Exact $pull '$Candidate -cnotmatch ''^ghcr\.io/open-webui/open-webui@sha256:[a-f0-9]{64}$''' '$Candidate -cne $expectedImage' 1
    . ([scriptblock]::Create($pull))
    foreach ($name in $targets.Keys) {
        $repo = $targets[$name]
        $row = @($inventory | Where-Object Container -CEQ $name)
        $special = $DashboardId -and $manual.Contains($name)
        $channel = if ($special) {$row[0].Source.Substring($repo.Length)} elseif ($name -ceq 'open-webui') {':main'} else {':latest'}
        if ($row.Count -ne 1 -or $row[0].Source -cne ($repo+$channel) -or $row[0].Health -cne 'healthy') {throw "Invalid media inventory for $name"}
        if ($row[0].Status -ceq 'UpstreamUnchanged') { $report.Media[$name]='Current'; continue }
        if ($row[0].Status -cne 'DigestChangedReview' -or $row[0].RemoteDigest -cnotmatch '^sha256:[a-f0-9]{64}$') {throw "Unverified candidate for $name"}
        $expectedImage = $repo+'@'+$row[0].RemoteDigest
        $live = Get-ContainerInfo $name
        if ($live.Image -ceq $row[0].RemoteDigest) { $report.Media[$name]='Current'; continue }
        # The scheduled batch can contain independent library and media updates.
        if (!$DashboardId) {
            $serviceScope = Get-WudScope $name
            $conflicts = @(Get-WudConflicts $serviceScope $name)
            if ($conflicts.Count) {
                $report.Media[$name] = 'Deferred by ' + ($conflicts -join ', ')
                Write-Report
                continue
            }
        }
        Invoke-V19ImmutablePull $expectedImage
        if ($special) {
            $guard = Open-TransactionLock (Join-Path $maintenance 'managed-update.lock')
            try {
                & "$PSScriptRoot\Assert-WUDV16Readiness.ps1" -ManagedLock $guard -ExpectedPolicySHA256 $policyHash -Container $name
                # AWAC takes the same lock inside its authenticated mode and update commands.
                if ($name -ceq 'ollama') { $guard.Dispose() }
                $python = 'C:\Program Files\HomeLab\AWAC\Runtime\Scripts\python.exe'
                & $python -I -B "$PSScriptRoot\Manual.py" $name $identity $row[0].Source $row[0].RemoteDigest $DashboardId
                if ($LASTEXITCODE) { throw "Manual update withheld or rolled back for $name" }
                $report.Media[$name]=$expectedImage
                Write-Report
                continue
            } finally { $guard.Dispose() }
        }
        $approval = @{Schema=1;Enabled=$true;ExpiresUtc=[datetimeoffset]::UtcNow.AddMinutes(15).ToString('o')
            AutomaticOpenWebUI=$false;ManualCandidates=@(@{Container=$name;CandidateImage=$expectedImage})}
        Save-StageText 'media-approval.json' ($approval | ConvertTo-Json -Compress -Depth 4)
        $hash = Get-Sha256 (Join-Path $stageRoot 'media-approval.json')
        Save-StageText 'media-dispatch.ps1' ($dispatcher.Replace('__HASH__',$hash).Replace('__LIVE__',$identity))
        $file = Join-Path $stageRoot 'media-dispatch.ps1'
        Assert-Parser $file
        $report.Media[$name]='Pending'
        Write-Report
        & (Join-Path $PSHOME 'pwsh.exe') -NoProfile -NonInteractive -File $file -Action Deploy -Container $name -CandidateImage $expectedImage -ConfirmDeploy | Out-Host
        if ($LASTEXITCODE -ne 0) { $report.Media[$name]='Failed or deferred'; throw "Media dispatcher stopped at $name" }
        $current = Get-ContainerInfo $name
        $imageId = Invoke-WudDocker @('image','inspect','--format','{{.Id}}',$expectedImage)
        if ($current.Image -cne $imageId -or $current.State.Health.Status -cne 'healthy' -or ($DashboardId -and $current.Id -ceq $identity)) { throw "Media verification failed for $name" }
        $report.Media[$name]=$expectedImage
        Write-Report
    }
    $report.MediaUpdates = @($report.Media.Values | Where-Object { $_ -match '@sha256:' }).Count
    Write-Host "Media updates verified: $($report.MediaUpdates)"
}

function Get-TrialAttempts([string]$ApprovalSHA256) {
    $receiptRoot = [IO.Path]::GetFullPath((Join-Path $maintenance 'managed-receipts')) + [IO.Path]::DirectorySeparatorChar
    foreach ($journalFile in Get-ChildItem -LiteralPath (Join-Path $maintenance 'attempt-journal') -File -Force) {
        $journalRecord = Get-Content -LiteralPath $journalFile.FullName -Raw | ConvertFrom-Json -AsHashtable -DateKind String
        if ($journalRecord.ApprovalHash -cne $ApprovalSHA256) { continue }
        $terminalPath = [IO.Path]::GetFullPath([string]$journalRecord.Receipt)
        if (-not $terminalPath.StartsWith($receiptRoot,[StringComparison]::OrdinalIgnoreCase) -or [IO.Path]::GetFileName($terminalPath) -cne 'receipt.json') { throw 'Unexpected trial receipt path.' }
        $terminal = if (Test-Path -LiteralPath $terminalPath -PathType Leaf) { Get-Content -LiteralPath $terminalPath -Raw | ConvertFrom-Json -AsHashtable -DateKind String } else { $null }
        [ordered]@{Container=$journalRecord.Container;CandidateImage=$journalRecord.CandidateImage;CandidateId=$journalRecord.CandidateId;ReceiptPath=$terminalPath;Status=if ($null -ne $terminal) {$terminal.Status} else {'Missing'};IdentityMatches=($null -ne $terminal -and $terminal.Container -ceq $journalRecord.Container -and $terminal.Candidate -ceq $journalRecord.CandidateId)}
    }
}
try {
    $runnerLock = Open-TransactionLock (Join-Path $maintenance 'v19-automatic-runner.lock')
    if ($Apply -and -not $ConfirmNoConcurrentMaintenance) { throw 'Explicit maintenance coordination confirmation is required for the supervised trial.' }
    $packagePins = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'PackageHashes.json') -Raw | ConvertFrom-Json -AsHashtable
    foreach ($fileName in $packagePins.Keys) { if ((Get-Sha256 (Join-Path $PSScriptRoot $fileName)) -cne $packagePins[$fileName]) { throw "Package fingerprint drift: $fileName" } }
    foreach ($scriptFile in Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.ps1' -File) { Assert-Parser $scriptFile.FullName }
    & (Join-Path $PSHOME 'pwsh.exe') -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'Test-V18Contract.ps1') | Out-Host
    if ($LASTEXITCODE -ne 0) { throw 'V18 contract fixtures failed.' }
    $protectedPins = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'ProtectedPins.json') -Raw | ConvertFrom-Json -AsHashtable
    Assert-ProtectedSources
    # Validate the signed request within its two-minute intake window, before the Docker preflight.
    if ($DashboardId) {
        $allowed = Get-MediaTargets
        $allowed['open-webui'] = 'ghcr.io/open-webui/open-webui'
        $rules = Get-Content "$PSScriptRoot\Manual.json" -Raw | ConvertFrom-Json -AsHashtable
        foreach ($entry in $rules.Keys) { $allowed[$entry] = $rules[$entry].repo }
        $dashboardRequest = Read-DashboardRequest $allowed
        $target = $dashboardRequest.container
        $report.DashboardId = $DashboardId
    }
    $scopeName = Get-WudScope $target
    Assert-WudNoConflict $scopeName $target
    Write-Host 'PASS: package parser, internal fingerprints and protected sources.'
    & (Join-Path $PSHOME 'pwsh.exe') -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'Test-RegistryRetry.ps1') | Out-Host
    if ($LASTEXITCODE -ne 0) { throw 'Registry retry fixtures failed.' }
    & (Join-Path $PSHOME 'pwsh.exe') -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'Test-ImmutablePull.ps1') | Out-Host
    if ($LASTEXITCODE -ne 0) { throw 'Immutable pull fixtures failed.' }
    foreach ($lockPath in @((Join-Path $composeRoot 'State\Registry-Recovery\recovery.lock'),(Join-Path $maintenance 'manual-bridge\worker.lock'),(Join-Path $maintenance 'coordinator.lock'),(Join-Path $maintenance 'managed-update.lock'))) { $heldLocks.Add((Open-TransactionLock $lockPath)) }
    Assert-Context
    Assert-Integrity
    Assert-WudRuntime
    $policyHash = Get-Sha256 $policyPath
    $baseline = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'V19Baseline.json') -Raw | ConvertFrom-Json -AsHashtable
    if ($policyHash -cne $baseline.PolicySHA256) { throw 'V19 approved policy fingerprint changed.' }
    Assert-Policy
    if ($scopeName -in 'AI','Shared') {
        Assert-V18CanonicalInputs
        Assert-V18LiveContract (Get-ContainerInfo 'open-webui')
    }
    & (Join-Path $PSScriptRoot 'Assert-WUDV16Readiness.ps1') -ManagedLock $heldLocks[3] -ExpectedPolicySHA256 $policyHash -Container $target
    $report.PolicySHA256 = $policyHash
    if (!$DashboardId) {
        $report.BeforeOpenWebUI = Get-OpenWebUISummary
        $otherBefore = @(Get-UnrelatedIdentities)
    }
    New-GuardedTrialSources $policyHash
    if (-not $Apply) {
        $report.Status='PreflightPassed'
        Write-Host 'DRY RUN PASS: no registry requests, production approval, or deployment.'
        return
    }
    if ($DashboardId) {
        Close-TransactionLocks
        $trialStarted=$true
        Invoke-MediaUpdates
        if ($report.MediaUpdates -ne 1) { throw 'No verified dashboard update' }
        $report.Status='DashboardVerified'
        return
    }
    if (!(Test-AiRelease)) { $report.Status='AwaitingControllerReview'; return }
    $authorizationId = 'WUD-V19-' + [guid]::NewGuid().ToString('N')
    $expiresUtc = [datetimeoffset]::UtcNow.AddMinutes(30).ToString('o')
    $approval = [ordered]@{Schema=1;Enabled=$true;ExpiresUtc=$expiresUtc;AutomaticOpenWebUI=$true;ManualCandidates=@();AuthorizationId=$authorizationId}
    $approvalText = $approval | ConvertTo-Json -Depth 8 -Compress
    $approvalHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($utf8.GetBytes($approvalText)))
    Save-StageText 'trial-approval.json' $approvalText
    if ((Get-Sha256 (Join-Path $stageRoot 'trial-approval.json')) -cne $approvalHash) { throw 'Staged trial approval fingerprint mismatch.' }
    $scope = [ordered]@{Schema=1;AuthorizationId=$authorizationId;ApprovalSHA256=$approvalHash;ExpiresUtc=$expiresUtc;PolicySHA256=$policyHash}
    Save-StageText 'TrialScope.json' ($scope | ConvertTo-Json -Depth 8 -Compress)
    $report.AuthorizationId=$authorizationId; $report.ApprovalSHA256=$approvalHash; $report.ExpiresUtc=$expiresUtc
    $report.Status='TrialAuthorized'; $report.TrialStage=$stageRoot
    Write-Report
    Assert-ProtectedSources
    # Release all four locks before starting the original coordinator logic. It acquires its
    # own coordinator lock; the dispatcher acquires managed-update.lock. No nested acquisition.
    Close-TransactionLocks
    $trialStarted=$true
    Write-Host 'PASS: private, 30-minute, Open WebUI-only approval staged. Production authorization remains absent.'
    Write-Host 'Running supervised automatic-policy trial. A genuine Open WebUI update may occur.'
    $trialCoordinator = Join-Path $stageRoot 'Invoke-WUD-ProductionCoordinator-GuardedTrial.ps1'
    & (Join-Path $PSHOME 'pwsh.exe') -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $trialCoordinator -Action Scheduled | Out-Host
    $report.CoordinatorExit=$LASTEXITCODE
    $report.Attempts=@(Get-TrialAttempts $approvalHash)
    $report.AfterOpenWebUI=Get-OpenWebUISummary
    $otherAfter=@(Get-UnrelatedIdentities)
    $report.UnrelatedContainerChanges=@(Compare-Object $otherBefore $otherAfter | Select-Object InputObject,SideIndicator)
    Assert-ProtectedSources
    $report.BreakerPresent=Test-Path -LiteralPath (Join-Path $maintenance 'deployment-blocked.json')
    $report.ProductionApprovalPresentAfter=Test-Path -LiteralPath (Join-Path $maintenance 'production-deployment-approved.json')
    $report.BridgeEnabledMarkerPresentAfter=Test-Path -LiteralPath (Join-Path $maintenance 'manual-bridge\enabled.json')
    if ($report.ProductionApprovalPresentAfter -or $report.BridgeEnabledMarkerPresentAfter) { throw 'Unexpected production authorization appeared during the trial; preserve it for review.' }
    if ($report.UnrelatedContainerChanges.Count) { throw 'Unrelated container identity changed during trial; review required.' }
    $conflict = Join-Path $stageRoot 'lock-conflict.txt'
    if ($report.CoordinatorExit -ne 0 -and !$report.BreakerPresent -and (Test-Path -LiteralPath $conflict -PathType Leaf)) {
        $name = [IO.File]::ReadAllText($conflict)
        if ($name -cin 'coordinator.lock','managed-update.lock') { throw "Maintenance tasks active: $name busy for 30 seconds" }
    }
    if ($report.CoordinatorExit -ne 0 -or $report.BreakerPresent) { throw 'Coordinator trial failed or withheld deployment. Existing breaker and recovery evidence preserved.' }
    if ($report.Attempts.Count -eq 1 -and $report.Attempts[0].Container -ceq 'open-webui' -and $report.Attempts[0].IdentityMatches -and $report.Attempts[0].Status -ceq 'Healthy' -and $report.AfterOpenWebUI.ImageId -ceq $report.Attempts[0].CandidateId -and $report.AfterOpenWebUI.Health -ceq 'healthy') {
        $report.Status='AutomaticRouteTrialPassed'
        $report.NotificationEvidence='Review matching managed-update ServiceAPI delivery and dashboard display separately.'
        Write-Host 'PASS: automatic route produced a matching Healthy receipt and running immutable Open WebUI image.'
    } elseif ($report.Attempts.Count -eq 0 -and $report.BeforeOpenWebUI.Id -ceq $report.AfterOpenWebUI.Id -and $report.BeforeOpenWebUI.ImageId -ceq $report.AfterOpenWebUI.ImageId -and $report.AfterOpenWebUI.Health -ceq 'healthy') {
        $report.Status='NoDeploymentPerformed'
        Write-Host 'REVIEW: coordinator completed without a deployment attempt. No live update acceptance credited.'
    } else { throw 'Trial receipt or running image evidence is inconclusive.' }
    Invoke-MediaUpdates
} catch {
    $report.Status=if ($trialStarted) {'TrialFailedOrWithheld'} else {'PreflightBlocked'}
    $report.Error=$_.Exception.Message
    if ($DashboardId) {
        $code = Get-WudBlockExit $report.Error
        if ($WudBlockCodes.ContainsKey($code)) {
            $report.Blocker = $WudBlockCodes[$code]
            exit $code
        }
    }
    throw
} finally {
    Close-TransactionLocks
    # This directory is unique and contains only the private trial. Never remove live authorization or a breaker.
    if (Test-Path -LiteralPath $stageRoot -PathType Container) {
        try { Remove-Item -LiteralPath $stageRoot -Recurse -Force -ErrorAction Stop; $report.StageRemoved=$true }
        catch { $report.StageRemoved=$false; $report.StageCleanupError=$_.Exception.Message; Write-Warning 'Private trial cleanup incomplete. Its approval expires automatically; no live approval was created.' }
    } else { $report.StageRemoved=$true }
    if ($null -ne $runnerLock) { $runnerLock.Dispose() }
    $env:WUD_V19_SCHEDULED_RUN = '0'
    $report.FinishedUtc=[datetimeoffset]::UtcNow.ToString('o')
    Write-Report
    Write-Host "REPORT: $reportPath"
    Write-Host 'Global production approval remains absent; each V19 run uses a private expiring approval.'
}
