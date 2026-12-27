#requires -Version 7.5
[CmdletBinding()]
param([switch]$Apply,[switch]$ConfirmNoConcurrentMaintenance)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
$PSNativeCommandUseErrorActionPreference=$false
$root='D:\Docker\Maintenance\WUD-Custom-Updates'
$destination=Join-Path $root 'V19-Automatic'
$taskName='Custom - WUD - Automatic Update Coordinator V19'
$pwsh=Join-Path $PSHOME 'pwsh.exe'
$stamp=Get-Date -Format yyyyMMdd-HHmmss-fff
$reportPath=Join-Path ([Environment]::GetFolderPath('Desktop')) "WUD-V19-Install-$stamp.json"
$report=[ordered]@{Schema=1;Status='PreflightPending';Apply=[bool]$Apply;TaskName=$taskName;InstallPath=$destination;ExistingCoordinatorModified=$false;GlobalApprovalPublished=$false;TaskCreated=$false;TaskEnabled=$false;Error=$null;StartedUtc=[datetimeoffset]::UtcNow.ToString('o')}
$installLock=$null;$createdTask=$false;$createdDirectory=$false
function Assert-Package([string]$Directory) {
    $pins=Get-Content -LiteralPath (Join-Path $Directory 'PackageHashes.json') -Raw | ConvertFrom-Json -AsHashtable
    foreach($filename in $pins.Keys) {
        if ($filename -cnotmatch '^[A-Za-z0-9_.-]+$') {throw 'Unexpected package filename.'}
        $path=Join-Path $Directory $filename
        if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -cne $pins[$filename]) {throw "Package fingerprint mismatch: $filename"}
        if ($filename.EndsWith('.ps1')) {
            $tokens=$null;$parserErrors=$null
            $null=[Management.Automation.Language.Parser]::ParseFile($path,[ref]$tokens,[ref]$parserErrors)
            if (@($parserErrors).Count) {throw "Parser failure: $filename : $($parserErrors[0].Message)"}
        }
    }
    return $pins
}
try {
    if ($Apply -and -not $ConfirmNoConcurrentMaintenance) {throw 'Maintenance confirmation required.'}
    $identity=[Security.Principal.WindowsIdentity]::GetCurrent()
    $principalCheck=[Security.Principal.WindowsPrincipal]::new($identity)
    if ($Apply -and -not $principalCheck.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {throw 'Run the installation from elevated PowerShell.'}
    if ([TimeZoneInfo]::Local.GetUtcOffset([datetime]::UtcNow) -ne [TimeSpan]::FromHours(3)) {throw 'Expected Jordan UTC+03 local schedule.'}
    $pins=Assert-Package $PSScriptRoot
    $installLock=[IO.File]::Open((Join-Path $root 'v19-install.lock'),'OpenOrCreate','ReadWrite','None')
    if (Test-Path -LiteralPath $destination) {throw 'V19 installation directory already exists. Preserve it and inspect previous receipt; no overwrite.'}
    if (@(Get-ScheduledTask -ErrorAction Stop | Where-Object {$_.TaskName -ceq $taskName -and $_.TaskPath -ceq '\'}).Count) {throw 'V19 task already exists; no overwrite.'}
    # The accepted runner performs complete guarded preflight, regression execution,
    # canonical lineage checks, and staged source parser checks without an approval or registry scan.
    & $pwsh -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'Invoke-WUDV19Automatic.ps1') | Out-Host
    if ($LASTEXITCODE -ne 0) {throw 'V19 dry-run preflight failed. No scheduled task installed.'}
    $report.Status='PreflightPassed'
    if (-not $Apply) {Write-Host 'PASS: installation preview. No scheduled task created.';return}
    foreach($marker in @('production-deployment-approved.json','deployment-blocked.json','manual-bridge\enabled.json')) {if(Test-Path -LiteralPath (Join-Path $root $marker)){throw "Unexpected marker: $marker"}}
    if (Test-Path -LiteralPath $destination) {throw 'Concurrent installation detected.'}
    New-Item -ItemType Directory -Path $destination -ErrorAction Stop | Out-Null
    $createdDirectory=$true
    foreach ($filename in $pins.Keys) {Copy-Item -LiteralPath (Join-Path $PSScriptRoot $filename) -Destination (Join-Path $destination $filename) -ErrorAction Stop}
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'PackageHashes.json') -Destination (Join-Path $destination 'PackageHashes.json') -ErrorAction Stop
    New-Item -ItemType Directory -Path (Join-Path $destination 'Reports') -ErrorAction Stop | Out-Null
    $null=Assert-Package $destination
    $installedScript=Join-Path $destination 'Invoke-WUDV19Automatic.ps1'
    $arguments='-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "'+$installedScript+'" -ScheduledRun -Apply -ConfirmNoConcurrentMaintenance'
    $action=New-ScheduledTaskAction -Execute $pwsh -Argument $arguments -WorkingDirectory $destination
    $triggers=@((New-ScheduledTaskTrigger -Daily -At ([datetime]::Today.AddHours(7).AddMinutes(10))),(New-ScheduledTaskTrigger -Daily -At ([datetime]::Today.AddHours(19).AddMinutes(10))))
    # Interactive token retains the verified Docker user context without storing credentials.
    $principal=New-ScheduledTaskPrincipal -UserId $identity.Name -LogonType Interactive -RunLevel Highest
    $settings=New-ScheduledTaskSettingsSet -Disable -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    $definition=New-ScheduledTask -Action $action -Trigger $triggers -Principal $principal -Settings $settings -Description 'V19: guarded Open WebUI-only automatic update, private expiring authorization, no global approval.'
    Register-ScheduledTask -TaskName $taskName -TaskPath '\' -InputObject $definition -ErrorAction Stop | Out-Null
    $createdTask=$true;$report.TaskCreated=$true
    $task=Get-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction Stop
    if ($task.Settings.Enabled -or @($task.Actions).Count -ne 1 -or $task.Actions[0].Execute -ine $pwsh -or $task.Actions[0].Arguments -cne $arguments -or @($task.Triggers).Count -ne 2 -or $task.Settings.MultipleInstances -ne 'IgnoreNew') {throw 'Registered task readback mismatch.'}
    $times=@($task.Triggers | ForEach-Object {([datetime]::Parse($_.StartBoundary)).ToString('HH:mm')} | Sort-Object)
    if (($times -join '|') -cne '07:10|19:10') {throw 'Registered schedule mismatch.'}
    if ($task.Principal.LogonType -ne 'Interactive' -or $task.Principal.RunLevel -ne 'Highest') {throw 'Registered task principal mismatch.'}
    $report.Principal=$identity.Name;$report.Schedule=$times;$report.LogonType='Interactive';$report.TaskXml=Export-ScheduledTask -TaskName $taskName -TaskPath '\'
    foreach($marker in @('production-deployment-approved.json','deployment-blocked.json','manual-bridge\enabled.json')) {if(Test-Path -LiteralPath (Join-Path $root $marker)){throw "Unexpected marker: $marker"}}
    Enable-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction Stop | Out-Null
    $task=Get-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction Stop
    if (-not $task.Settings.Enabled -or $task.State -notin @('Ready','Running')) {throw 'Task enablement readback failed.'}
    $report.TaskEnabled=$true;$report.Status='InstalledAndEnabled';$report.NextRun=(Get-ScheduledTaskInfo -TaskName $taskName -TaskPath '\').NextRunTime
    Write-Host 'PASS: dedicated V19 automatic-update task installed and enabled. Existing coordinator and global authorization untouched.' -ForegroundColor Green
    Write-Host "NEXT RUN: $($report.NextRun)"
} catch {
    $report.Status='InstallationBlocked';$report.Error=$_.Exception.Message
    if ($createdTask) {
        try {Disable-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction Stop | Out-Null;$report.TaskEnabled=$false} catch {$report.TaskDisableError=$_.Exception.Message}
    }
    # Preserve any new files and disabled task for investigation instead of deleting evidence.
    $report.InstallDirectoryCreated=$createdDirectory
    throw
} finally {
    if ($null -ne $installLock) {$installLock.Dispose()}
    $report.FinishedUtc=[datetimeoffset]::UtcNow.ToString('o')
    [IO.File]::WriteAllText($reportPath,($report|ConvertTo-Json -Depth 20),[Text.UTF8Encoding]::new($false))
    Write-Host "REPORT: $reportPath"
}
