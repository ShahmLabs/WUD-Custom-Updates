#requires -Version 7.5
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$root = 'D:\Docker\Maintenance\WUD-Custom-Updates'
$install = Join-Path $root 'SQLite-Backup-Automation'
$markerPath = Join-Path $install 'deployment-owner.json'
$manifestPath = Join-Path $install 'payload-manifest.json'
$backupTaskName = 'Custom - WUD - SQLite Online Backup'
$retentionTaskName = 'Custom - WUD - SQLite Backup Retention'
$coordinatorTaskName = 'Custom - WUD - Managed Update Coordinator'
$legacyRetentionTaskName = 'Custom - WUD - Recovery Retention'
$wscript = Join-Path $env:WINDIR 'System32\wscript.exe'
$currentIdentity = [Security.Principal.WindowsIdentity]::GetCurrent()

function Resolve-TaskPrincipalSid {
    param([AllowNull()][string]$Principal)
    if ([string]::IsNullOrWhiteSpace($Principal)) { return $null }
    $value = $Principal.Trim()
    if ($value -match '^S-\d-\d+(?:-\d+)+$') {
        try { return ([Security.Principal.SecurityIdentifier]::new($value)).Value }
        catch { return $null }
    }
    $candidates = [Collections.Generic.List[string]]::new()
    $candidates.Add($value)
    if ($value -notmatch '[\\/]') {
        foreach ($prefix in @($env:USERDOMAIN,$env:COMPUTERNAME,'.')) {
            if (-not [string]::IsNullOrWhiteSpace([string]$prefix)) {
                $candidates.Add(('{0}\{1}' -f $prefix,$value))
            }
        }
    }
    foreach ($candidate in @($candidates | Select-Object -Unique)) {
        try {
            return ([Security.Principal.NTAccount]::new($candidate)).Translate(
                [Security.Principal.SecurityIdentifier]
            ).Value
        } catch { }
    }
    return $null
}

function Assert-Condition {
    param([Parameter(Mandatory)][bool]$Condition,[Parameter(Mandatory)][string]$Message)
    if (-not $Condition) { throw $Message }
    Write-Host "PASS: $Message"
}

function Get-TaskXml {
    param([Parameter(Mandatory)][string]$Name)
    $task = Get-ScheduledTask -TaskName $Name -TaskPath '\' -ErrorAction Stop
    if ($task.State -notin @('Ready','Running')) { throw "Task is not enabled/ready: $Name ($($task.State))" }
    $xmlText = Export-ScheduledTask -TaskName $Name -TaskPath '\' -ErrorAction Stop
    [xml]$xml = $xmlText
    $ns = [Xml.XmlNamespaceManager]::new($xml.NameTable)
    $ns.AddNamespace('t','http://schemas.microsoft.com/windows/2004/02/mit/task')
    return [pscustomobject]@{ Task = $task; Xml = $xml; Ns = $ns }
}

function Assert-TaskAction {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$ExpectedArguments
    )
    $snapshot = Get-TaskXml -Name $Name
    $exec = $snapshot.Xml.SelectSingleNode('/t:Task/t:Actions/t:Exec',$snapshot.Ns)
    Assert-Condition -Condition ($null -ne $exec) -Message "$Name has one executable task action."
    Assert-Condition -Condition ([string]$exec.Command -ieq $wscript) -Message "$Name uses the expected Windows Script Host executable."
    Assert-Condition -Condition ([string]$exec.Arguments -ieq $ExpectedArguments) -Message "$Name launcher/action path matches the expected deployment."
    return $snapshot
}

function Assert-DailyTrigger {
    param(
        [Parameter(Mandatory)][object]$Snapshot,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string[]]$ExpectedTimes
    )
    $nodes = @($Snapshot.Xml.SelectNodes('/t:Task/t:Triggers/t:CalendarTrigger',$Snapshot.Ns))
    Assert-Condition -Condition ($nodes.Count -eq $ExpectedTimes.Count) -Message "$Name has the expected number of daily calendar triggers."
    $actualTimes = @()
    foreach ($node in $nodes) {
        $daily = $node.SelectSingleNode('t:ScheduleByDay/t:DaysInterval',$Snapshot.Ns)
        if ($null -eq $daily -or [int]$daily.InnerText -ne 1) {
            throw "$Name contains a non-daily or non-24-hour trigger."
        }
        $boundary = [DateTimeOffset]::Parse([string]$node.StartBoundary,[Globalization.CultureInfo]::InvariantCulture)
        $actualTimes += $boundary.ToString('HH:mm')
    }
    $actualSorted = @($actualTimes | Sort-Object)
    $expectedSorted = @($ExpectedTimes | Sort-Object)
    Assert-Condition -Condition (@(Compare-Object $actualSorted $expectedSorted).Count -eq 0) `
        -Message "$Name daily trigger times match: $($ExpectedTimes -join ', ')."
}

Assert-Condition -Condition ([TimeZoneInfo]::Local.GetUtcOffset([datetime]::Now).TotalMinutes -eq 180) `
    -Message 'Windows local timezone offset is UTC+03:00 for the Asia/Amman schedule.'
if (-not (Test-Path -LiteralPath $root -PathType Container) -or
    -not (Test-Path -LiteralPath $install -PathType Container) -or
    -not (Test-Path -LiteralPath $markerPath -PathType Leaf) -or
    -not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
    throw 'WUD SQLite automation install directory, ownership marker, or payload manifest is missing.'
}
foreach ($path in @($root,$install,$markerPath,$manifestPath)) {
    $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
    Assert-Condition -Condition (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) `
        -Message "Path is not a reparse point: $path"
}

$marker = Get-Content -LiteralPath $markerPath -Raw | ConvertFrom-Json -AsHashtable
Assert-Condition -Condition ($marker.schema -eq 1 -and $marker.install_path -ceq $install -and
    [string]$marker.powershell_path -and (Test-Path -LiteralPath ([string]$marker.powershell_path) -PathType Leaf) -and
    [string]$marker.owner_sid -ceq $currentIdentity.User.Value) `
    -Message 'Deployment ownership marker identifies this install directory, PowerShell executable, and current user SID.'
$manifestHash = (Get-FileHash -LiteralPath $manifestPath -Algorithm SHA256).Hash.ToLowerInvariant()
Assert-Condition -Condition ($manifestHash -ceq ([string]$marker.payload_manifest_sha256).ToLowerInvariant()) `
    -Message 'Installed payload manifest matches its deployment ownership hash.'
$manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json -AsHashtable
foreach ($entry in @($manifest.files)) {
    $name = [string]$entry.name
    if ([IO.Path]::GetFileName($name) -cne $name -or $name -match '[\\/]') { throw "Unsafe payload manifest entry: $name" }
    $path = Join-Path $install $name
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "Installed payload file missing: $name" }
    $actual = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
    Assert-Condition -Condition ($actual -ceq ([string]$entry.sha256).ToLowerInvariant()) `
        -Message "Installed payload SHA256 verified: $name"
}

$launchers = @(
    @{ Name = 'Run-WUD-SQLite-Backup-Hidden.vbs'; Hash = [string]$marker.launchers.backup_sha256 },
    @{ Name = 'Run-WUD-SQLite-Backup-Retention-Hidden.vbs'; Hash = [string]$marker.launchers.retention_sha256 }
)
foreach ($launcher in $launchers) {
    $path = Join-Path $install $launcher.Name
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "Installed launcher missing: $($launcher.Name)" }
    $actual = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
    Assert-Condition -Condition ($actual -ceq $launcher.Hash.ToLowerInvariant()) `
        -Message "Installed launcher SHA256 verified: $($launcher.Name)"
}

$backupLauncher = Join-Path $install 'Run-WUD-SQLite-Backup-Hidden.vbs'
$retentionLauncher = Join-Path $install 'Run-WUD-SQLite-Backup-Retention-Hidden.vbs'
$backupArgs = '//B //Nologo "' + $backupLauncher + '"'
$retentionArgs = '//B //Nologo "' + $retentionLauncher + '"'
$backupSnapshot = Assert-TaskAction -Name $backupTaskName -ExpectedArguments $backupArgs
$retentionSnapshot = Assert-TaskAction -Name $retentionTaskName -ExpectedArguments $retentionArgs
Assert-DailyTrigger -Snapshot $backupSnapshot -Name $backupTaskName -ExpectedTimes @('03:20')
Assert-DailyTrigger -Snapshot $retentionSnapshot -Name $retentionTaskName -ExpectedTimes @('03:40')

foreach ($snapshot in @($backupSnapshot,$retentionSnapshot)) {
    Assert-Condition -Condition ([string]$snapshot.Task.Principal.LogonType -in @('InteractiveToken','Interactive')) `
        -Message "$($snapshot.Task.TaskName) uses an interactive user token."
    $principalSid = Resolve-TaskPrincipalSid -Principal ([string]$snapshot.Task.Principal.UserId)
    Assert-Condition -Condition ($null -ne $principalSid -and $principalSid -ceq $currentIdentity.User.Value) `
        -Message "$($snapshot.Task.TaskName) principal resolves to the current user's SID."
    Assert-Condition -Condition ([string]$snapshot.Task.Principal.RunLevel -in @('Limited','LeastPrivilege')) `
        -Message "$($snapshot.Task.TaskName) runs at least privilege."
    Assert-Condition -Condition ([bool]$snapshot.Task.Settings.StartWhenAvailable) `
        -Message "$($snapshot.Task.TaskName) starts when an earlier scheduled run was missed."
    Assert-Condition -Condition ([string]$snapshot.Task.Settings.MultipleInstances -in @('IgnoreNew','IgnoreNewInstances')) `
        -Message "$($snapshot.Task.TaskName) ignores overlapping instances."
}

# Confirm the pre-existing WUD coordinator and image/recovery retention task
# still use their previously audited launchers and schedules.
$settingsPath = 'D:\Docker\Maintenance\Notification-ServiceAPI\bridge-settings.json'
$submitPath = 'D:\Docker\Maintenance\Notification-ServiceAPI\Submit-UnifiedEvent.ps1'
if (-not (Test-Path -LiteralPath $settingsPath -PathType Leaf) -or -not (Test-Path -LiteralPath $submitPath -PathType Leaf)) {
    throw 'ServiceAPI integration files are missing.'
}
$serviceSettings = Get-Content -LiteralPath $settingsPath -Raw | ConvertFrom-Json -AsHashtable
$serviceTargets = $serviceSettings.targets
Assert-Condition -Condition ($serviceTargets.watcher -and $serviceTargets.watcher -ceq $serviceTargets.available -and
    $serviceTargets.watcher -ceq $serviceTargets.rollback -and $serviceTargets.watcher -cne $serviceTargets.kuma) `
    -Message 'ServiceAPI watcher routing still matches the dedicated WUD destination.'
$retentionWrapper = Get-Content -LiteralPath (Join-Path $install 'Invoke-WUD-SQLite-Backup-Retention-Scheduled.ps1') -Raw
Assert-Condition -Condition ($retentionWrapper.Contains("'-Mode','Apply'") -and $retentionWrapper.Contains('Submit-UnifiedEvent.ps1')) `
    -Message 'Scheduled retention wrapper uses Apply mode and the existing ServiceAPI integration.'
$coordinatorArgs = '//B //Nologo "D:\Docker\Maintenance\WUD-Custom-Updates\Run-ManagedUpdateCoordinator-Hidden.vbs"'
$legacyRetentionArgs = '//B //Nologo "D:\Docker\Maintenance\WUD-Custom-Updates\Run-RecoveryRetention-Hidden.vbs"'
$coordinatorSnapshot = Assert-TaskAction -Name $coordinatorTaskName -ExpectedArguments $coordinatorArgs
$legacyRetentionSnapshot = Assert-TaskAction -Name $legacyRetentionTaskName -ExpectedArguments $legacyRetentionArgs
Assert-DailyTrigger -Snapshot $coordinatorSnapshot -Name $coordinatorTaskName -ExpectedTimes @('04:10','16:10')
$legacyWeekly = @($legacyRetentionSnapshot.Xml.SelectNodes('/t:Task/t:Triggers/t:CalendarTrigger',$legacyRetentionSnapshot.Ns))
Assert-Condition -Condition ($legacyWeekly.Count -eq 1) -Message 'Existing recovery-retention task still has one weekly trigger.'
$weeklyNode = $legacyWeekly[0]
$weeklySchedule = $weeklyNode.SelectSingleNode('t:ScheduleByWeek/t:WeeksInterval',$legacyRetentionSnapshot.Ns)
$sundayNode = $weeklyNode.SelectSingleNode('t:ScheduleByWeek/t:DaysOfWeek/t:Sunday',$legacyRetentionSnapshot.Ns)
$weeklyTime = ([DateTimeOffset]::Parse([string]$weeklyNode.StartBoundary,[Globalization.CultureInfo]::InvariantCulture)).ToString('HH:mm')
Assert-Condition -Condition ($null -ne $weeklySchedule -and [int]$weeklySchedule.InnerText -eq 1 -and $null -ne $sundayNode -and $weeklyTime -ceq '05:30') `
    -Message 'Existing recovery-retention task remains weekly Sunday at 05:30.'

Write-Host 'INDEPENDENT DEPLOYMENT VERIFICATION PASS. No files, tasks, containers, volumes, databases, or backups were changed.'
