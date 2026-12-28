#requires -Version 7.5
[CmdletBinding()]
param(
    [ValidateSet('Plan','Install','Update','Verify','Uninstall')]
    [string]$Action = 'Plan'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:Root = 'D:\Docker\Maintenance\WUD-Custom-Updates'
$script:BackupRoot = Join-Path $script:Root 'Backups'
$script:InstallDirectory = Join-Path $script:Root 'SQLite-Backup-Automation'
$script:MarkerPath = Join-Path $script:InstallDirectory 'deployment-owner.json'
$script:BackupTaskName = 'Custom - WUD - SQLite Online Backup'
$script:RetentionTaskName = 'Custom - WUD - SQLite Backup Retention'
$script:BackupTime = '03:20'
$script:RetentionTime = '03:40'
$script:PayloadManifestName = 'payload-manifest.json'
$script:SupportedUpdateVersions = @(
    'WUD SQLite Backup Automation Deployment V1.2',
    'WUD SQLite Backup Automation Deployment V1.3',
    'WUD SQLite Backup Automation Deployment V1.4',
    'WUD SQLite Backup Automation Deployment V1.5'
)
$script:RequiredPaths = @(
    'D:\Docker\Maintenance\Notification-ServiceAPI\bridge-settings.json',
    'D:\Docker\Maintenance\Notification-ServiceAPI\Submit-UnifiedEvent.ps1'
)

function Write-Status {
    param([Parameter(Mandatory)][string]$Message)
    Write-Host ('[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'),$Message)
}

function Get-CurrentPowerShellPath {
    $path = (Get-Process -Id $PID -ErrorAction Stop).Path
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw 'The current PowerShell executable path cannot be verified.'
    }
    return $path
}

function Assert-NotReparsePoint {
    param([Parameter(Mandatory)][string]$Path)
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Refusing reparse-point path: $Path"
    }
}

function Get-PayloadManifest {
    param([Parameter(Mandatory)][string]$Directory)
    $path = Join-Path $Directory $script:PayloadManifestName
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "Payload manifest is missing: $path"
    }
    $manifest = Get-Content -LiteralPath $path -Raw -ErrorAction Stop |
        ConvertFrom-Json -AsHashtable -ErrorAction Stop
    if ($manifest.schema -ne 1 -or @($manifest.files).Count -lt 5) {
        throw 'Payload manifest schema or file inventory is invalid.'
    }
    return $manifest
}

function Assert-PayloadIntegrity {
    param([Parameter(Mandatory)][string]$Directory)
    $manifest = Get-PayloadManifest -Directory $Directory
    foreach ($entry in @($manifest.files)) {
        $name = [string]$entry.name
        if ([IO.Path]::GetFileName($name) -cne $name -or $name -match '[\\/]') {
            throw "Unsafe payload manifest entry: $name"
        }
        $path = Join-Path $Directory $name
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            throw "Payload file is missing: $name"
        }
        $actual = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actual -cne ([string]$entry.sha256).ToLowerInvariant()) {
            throw "Payload SHA256 mismatch: $name"
        }
    }
    return $manifest
}

function Get-ExistingTask {
    param([Parameter(Mandatory)][string]$Name)
    return Get-ScheduledTask -TaskName $Name -TaskPath '\' -ErrorAction SilentlyContinue
}

function Get-CurrentUserSid {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    if ($null -eq $identity.User) {
        throw 'The current Windows identity does not expose a user SID.'
    }
    return $identity.User.Value
}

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

function Test-TaskPrincipalMatchesCurrentUser {
    param([AllowNull()][string]$Principal)
    $actualSid = Resolve-TaskPrincipalSid -Principal $Principal
    return ($null -ne $actualSid -and $actualSid -ceq (Get-CurrentUserSid))
}

function Assert-HostPrerequisites {
    if (-not (Test-Path -LiteralPath $script:Root -PathType Container)) {
        throw "WUD maintenance root is missing: $script:Root"
    }
    if (-not (Test-Path -LiteralPath $script:BackupRoot -PathType Container)) {
        throw "WUD backup root is missing: $script:BackupRoot"
    }
    Assert-NotReparsePoint -Path $script:Root
    Assert-NotReparsePoint -Path $script:BackupRoot

    $pwshPath = Get-CurrentPowerShellPath
    if ([TimeZoneInfo]::Local.GetUtcOffset([datetime]::Now).TotalMinutes -ne 180) {
        throw 'Windows local timezone must currently be UTC+03:00 for the Asia/Amman task schedule.'
    }
    if ((Get-Command docker.exe -CommandType Application -ErrorAction SilentlyContinue) -eq $null) {
        throw 'docker.exe is not available in the current user task environment.'
    }
    $wscriptPath = Join-Path $env:WINDIR 'System32\wscript.exe'
    if (-not (Test-Path -LiteralPath $wscriptPath -PathType Leaf)) {
        throw 'Windows Script Host executable is missing.'
    }

    foreach ($path in $script:RequiredPaths) {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            throw "Required ServiceAPI integration file is missing: $path"
        }
    }
    $settings = Get-Content -LiteralPath $script:RequiredPaths[0] -Raw -ErrorAction Stop |
        ConvertFrom-Json -AsHashtable -ErrorAction Stop
    $targets = $settings.targets
    if (-not $targets.watcher -or
        $targets.watcher -cne $targets.available -or
        $targets.watcher -cne $targets.rollback -or
        $targets.watcher -ceq $targets.kuma) {
        throw 'Dedicated WUD ServiceAPI watcher routing does not match the expected routing contract.'
    }

    return [pscustomobject]@{ PowerShell = $pwshPath; WScript = $wscriptPath }
}

function Get-TaskActionPath {
    param([Parameter(Mandatory)][string]$LauncherPath)
    return ('//B //Nologo "{0}"' -f $LauncherPath)
}

function Test-TaskActionMatches {
    param([Parameter(Mandatory)][object]$Task,[Parameter(Mandatory)][string]$LauncherPath)
    $actions = @($Task.Actions)
    if ($actions.Count -ne 1) { return $false }
    $expectedWScript = Join-Path $env:WINDIR 'System32\wscript.exe'
    return ([string]$actions[0].Execute -ieq $expectedWScript -and
        [string]$actions[0].Arguments -ieq (Get-TaskActionPath -LauncherPath $LauncherPath))
}

function Test-TaskOwned {
    param([Parameter(Mandatory)][string]$Name,[Parameter(Mandatory)][string]$LauncherPath)
    $task = Get-ExistingTask -Name $Name
    if ($null -eq $task) { return $false }
    return ((Test-TaskActionMatches -Task $task -LauncherPath $LauncherPath) -and
        (Test-TaskPrincipalMatchesCurrentUser -Principal ([string]$task.Principal.UserId)))
}

function Test-InstalledTask {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$LauncherPath,
        [Parameter(Mandatory)][string]$ExpectedTime
    )
    $task = Get-ExistingTask -Name $Name
    if ($null -eq $task) { throw "Scheduled task is missing: $Name" }
    if (-not (Test-TaskActionMatches -Task $task -LauncherPath $LauncherPath)) {
        throw "Scheduled task action does not match the installed launcher: $Name"
    }
    if ($task.State -notin @('Ready','Running')) { throw "Scheduled task is not enabled/ready: $Name ($($task.State))" }
    if (@($task.Triggers).Count -ne 1) { throw "Unexpected trigger count for $Name" }
    $trigger = @($task.Triggers)[0]
    $triggerClass = [string]$trigger.CimClass.CimClassName
    if ($triggerClass -notmatch 'DailyTrigger' -or [int]$trigger.DaysInterval -ne 1) {
        throw "Scheduled task is not configured for a daily trigger: $Name"
    }
    $actualTime = ([datetime]$trigger.StartBoundary).ToString('HH:mm')
    if ($actualTime -cne $ExpectedTime) { throw "Unexpected trigger time for $Name. Expected $ExpectedTime, found $actualTime." }
    if ([string]$task.Principal.LogonType -notin @('InteractiveToken','Interactive')) {
        throw "Scheduled task is not using the interactive user token: $Name"
    }
    $principalSid = Resolve-TaskPrincipalSid -Principal ([string]$task.Principal.UserId)
    $currentSid = Get-CurrentUserSid
    if ($null -eq $principalSid -or $principalSid -cne $currentSid) {
        throw ("Scheduled task principal SID mismatch for {0}. Configured principal='{1}', resolved SID='{2}', expected current SID='{3}'." -f `
            $Name,[string]$task.Principal.UserId,[string]$principalSid,$currentSid)
    }
    if ([string]$task.Principal.RunLevel -notin @('Limited','LeastPrivilege')) {
        throw "Scheduled task is not registered at least privilege: $Name"
    }
    if (-not [bool]$task.Settings.StartWhenAvailable -or
        [string]$task.Settings.MultipleInstances -notin @('IgnoreNew','IgnoreNewInstances')) {
        throw "Scheduled task start/instance settings are not correct: $Name"
    }
    Write-Status "PASS: scheduled task verified: $Name at $ExpectedTime (Amman local time)."
}


function Assert-LauncherIntegrity {
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Marker)
    if (-not $Marker.launchers -or
        [string]::IsNullOrWhiteSpace([string]$Marker.launchers.backup_sha256) -or
        [string]::IsNullOrWhiteSpace([string]$Marker.launchers.retention_sha256)) {
        throw 'Launcher ownership hashes are missing from the deployment marker.'
    }
    $launchers = @(
        @{ Name = 'Run-WUD-SQLite-Backup-Hidden.vbs'; Hash = [string]$Marker.launchers.backup_sha256 },
        @{ Name = 'Run-WUD-SQLite-Backup-Retention-Hidden.vbs'; Hash = [string]$Marker.launchers.retention_sha256 }
    )
    foreach ($launcher in $launchers) {
        $path = Join-Path $script:InstallDirectory $launcher.Name
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            throw "Package-owned launcher is missing: $($launcher.Name)"
        }
        $actual = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actual -cne $launcher.Hash.ToLowerInvariant()) {
            throw "Package-owned launcher hash mismatch: $($launcher.Name)"
        }
    }
}

function Test-Installation {
    if (-not (Test-Path -LiteralPath $script:MarkerPath -PathType Leaf)) {
        throw 'Deployment ownership marker is missing. Refusing to claim or remove this installation.'
    }
    Assert-NotReparsePoint -Path $script:InstallDirectory
    Assert-NotReparsePoint -Path $script:MarkerPath
    $marker = Get-Content -LiteralPath $script:MarkerPath -Raw -ErrorAction Stop |
        ConvertFrom-Json -AsHashtable -ErrorAction Stop
    if ($marker.schema -ne 1 -or $marker.install_path -cne $script:InstallDirectory -or
        $marker.backup_task -cne $script:BackupTaskName -or
        $marker.retention_task -cne $script:RetentionTaskName -or
        [string]::IsNullOrWhiteSpace([string]$marker.payload_manifest_sha256) -or
        [string]::IsNullOrWhiteSpace([string]$marker.powershell_path) -or
        [string]$marker.owner_sid -cne (Get-CurrentUserSid)) {
        throw 'Deployment ownership marker does not match this package.'
    }
    if (-not (Test-Path -LiteralPath ([string]$marker.powershell_path) -PathType Leaf)) {
        throw 'Recorded PowerShell executable is missing. Scheduled tasks cannot be verified.'
    }
    $installedManifestHash = (Get-FileHash -LiteralPath (Join-Path $script:InstallDirectory $script:PayloadManifestName) -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($installedManifestHash -cne ([string]$marker.payload_manifest_sha256).ToLowerInvariant()) {
        throw 'Installed payload manifest SHA256 does not match the deployment ownership marker.'
    }
    $null = Assert-PayloadIntegrity -Directory $script:InstallDirectory
    Assert-LauncherIntegrity -Marker $marker
    Test-InstalledTask -Name $script:BackupTaskName `
        -LauncherPath (Join-Path $script:InstallDirectory 'Run-WUD-SQLite-Backup-Hidden.vbs') `
        -ExpectedTime $script:BackupTime
    Test-InstalledTask -Name $script:RetentionTaskName `
        -LauncherPath (Join-Path $script:InstallDirectory 'Run-WUD-SQLite-Backup-Retention-Hidden.vbs') `
        -ExpectedTime $script:RetentionTime
    Write-Status 'PASS: both workers, payload hashes, task actions, principals and daily schedules verified.'
}

function New-HiddenLauncher {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$PowerShellPath,
        [Parameter(Mandatory)][string]$ScriptPath,
        [string[]]$Arguments = @()
    )
    $argumentText = @('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',('"{0}"' -f $ScriptPath)) + $Arguments
    $command = '"{0}" {1}' -f $PowerShellPath,($argumentText -join ' ')
    $vbs = @(
        'Set s = CreateObject("WScript.Shell")',
        ('WScript.Quit s.Run("{0}", 0, False)' -f $command.Replace('"','""'))
    ) -join "`r`n"
    Set-Content -LiteralPath $Path -Value $vbs -Encoding ascii
}

function Register-InteractiveTaskFromXml {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Launcher,
        [Parameter(Mandatory)][string]$Time,
        [Parameter(Mandatory)][string]$Description
    )

    $sid = [Security.SecurityElement]::Escape((Get-CurrentUserSid))
    $wscript = [Security.SecurityElement]::Escape((Join-Path $env:WINDIR 'System32\wscript.exe'))
    $arguments = [Security.SecurityElement]::Escape((Get-TaskActionPath -LauncherPath $Launcher))
    $safeDescription = [Security.SecurityElement]::Escape($Description)

    $parts = $Time.Split(':')
    $start = (Get-Date).Date.AddHours([int]$parts[0]).AddMinutes([int]$parts[1])
    if ($start -le (Get-Date)) { $start = $start.AddDays(1) }
    $boundary = $start.ToString("yyyy-MM-dd'T'HH:mm:sszzz",[Globalization.CultureInfo]::InvariantCulture)

    # Register explicit Task Scheduler XML. Existing production tasks use this
    # SID + InteractiveToken representation. This avoids the invalid UserId XML
    # emitted by the previous New-ScheduledTaskPrincipal registration attempts.
    $xml = @"
<Task version="1.3" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>$safeDescription</Description>
  </RegistrationInfo>
  <Principals>
    <Principal id="Author">
      <UserId>$sid</UserId>
      <LogonType>InteractiveToken</LogonType>
      <RunLevel>LeastPrivilege</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <ExecutionTimeLimit>PT30M</ExecutionTimeLimit>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <StartWhenAvailable>true</StartWhenAvailable>
  </Settings>
  <Triggers>
    <CalendarTrigger>
      <StartBoundary>$boundary</StartBoundary>
      <Enabled>true</Enabled>
      <ScheduleByDay>
        <DaysInterval>1</DaysInterval>
      </ScheduleByDay>
    </CalendarTrigger>
  </Triggers>
  <Actions Context="Author">
    <Exec>
      <Command>$wscript</Command>
      <Arguments>$arguments</Arguments>
    </Exec>
  </Actions>
</Task>
"@

    try { $parsedXml = [xml]$xml } catch { throw "Generated task XML is invalid for ${Name}: $($_.Exception.Message)" }
    Register-ScheduledTask -TaskName $Name -TaskPath '\' -Xml $xml -ErrorAction Stop | Out-Null
}

function Register-BackupTask {
    param([Parameter(Mandatory)][string]$Name,[Parameter(Mandatory)][string]$Launcher)
    Register-InteractiveTaskFromXml -Name $Name -Launcher $Launcher -Time $script:BackupTime `
        -Description 'Non-disruptive WUD SQLite online backup with independent verification and ServiceAPI transition notifications.'
}

function Register-RetentionTask {
    param([Parameter(Mandatory)][string]$Name,[Parameter(Mandatory)][string]$Launcher)
    Register-InteractiveTaskFromXml -Name $Name -Launcher $Launcher -Time $script:RetentionTime `
        -Description 'Fail-closed WUD SQLite backup retention. Keeps at least three verified recovery points and reports attention/recovery through ServiceAPI.'
}


function Invoke-Install {
    $sourceDirectory = Split-Path -Parent $PSCommandPath
    $null = Assert-PayloadIntegrity -Directory $sourceDirectory
    $hostInfo = Assert-HostPrerequisites

    if (Test-Path -LiteralPath $script:InstallDirectory) {
        if (Test-Path -LiteralPath $script:MarkerPath -PathType Leaf) {
            Test-Installation
            Write-Status 'Already installed and verified. No changes made.'
            return
        }
        throw "Install directory already exists without this package's ownership marker: $script:InstallDirectory"
    }
    foreach ($taskName in @($script:BackupTaskName,$script:RetentionTaskName)) {
        if ($null -ne (Get-ExistingTask -Name $taskName)) {
            throw "Task already exists and is not owned by this installation. Refusing to replace it: $taskName"
        }
    }

    $installId = [guid]::NewGuid().ToString('N')
    $staging = Join-Path $script:Root ('.SQLite-Backup-Automation.installing-' + $installId)
    $registered = [Collections.Generic.List[string]]::new()
    try {
        New-Item -ItemType Directory -Path $staging -ErrorAction Stop | Out-Null
        $manifest = Get-PayloadManifest -Directory $sourceDirectory
        $manifestHash = (Get-FileHash -LiteralPath (Join-Path $sourceDirectory $script:PayloadManifestName) -Algorithm SHA256).Hash.ToLowerInvariant()
        foreach ($entry in @($manifest.files)) {
            Copy-Item -LiteralPath (Join-Path $sourceDirectory ([string]$entry.name)) `
                -Destination (Join-Path $staging ([string]$entry.name)) -ErrorAction Stop
        }
        Copy-Item -LiteralPath (Join-Path $sourceDirectory $script:PayloadManifestName) `
            -Destination (Join-Path $staging $script:PayloadManifestName) -ErrorAction Stop

        New-HiddenLauncher -Path (Join-Path $staging 'Run-WUD-SQLite-Backup-Hidden.vbs') `
            -PowerShellPath $hostInfo.PowerShell `
            -ScriptPath (Join-Path $script:InstallDirectory 'Invoke-WUD-SQLite-Backup.ps1')
        New-HiddenLauncher -Path (Join-Path $staging 'Run-WUD-SQLite-Backup-Retention-Hidden.vbs') `
            -PowerShellPath $hostInfo.PowerShell `
            -ScriptPath (Join-Path $script:InstallDirectory 'Invoke-WUD-SQLite-Backup-Retention-Scheduled.ps1')
        $backupLauncherHash = (Get-FileHash -LiteralPath (Join-Path $staging 'Run-WUD-SQLite-Backup-Hidden.vbs') -Algorithm SHA256).Hash.ToLowerInvariant()
        $retentionLauncherHash = (Get-FileHash -LiteralPath (Join-Path $staging 'Run-WUD-SQLite-Backup-Retention-Hidden.vbs') -Algorithm SHA256).Hash.ToLowerInvariant()

        $marker = @{
            schema = 1
            install_id = $installId
            owner_sid = (Get-CurrentUserSid)
            installed_utc = [datetime]::UtcNow.ToString('o')
            install_path = $script:InstallDirectory
            powershell_path = $hostInfo.PowerShell
            backup_task = $script:BackupTaskName
            retention_task = $script:RetentionTaskName
            backup_time_local = $script:BackupTime
            retention_time_local = $script:RetentionTime
            timezone = 'Asia/Amman'
            payload_manifest_sha256 = $manifestHash
            launchers = @{ backup_sha256 = $backupLauncherHash; retention_sha256 = $retentionLauncherHash }
        }
        Set-Content -LiteralPath (Join-Path $staging 'deployment-owner.json') `
            -Value (ConvertTo-Json -InputObject $marker -Depth 8) -Encoding utf8NoBOM
        Move-Item -LiteralPath $staging -Destination $script:InstallDirectory -ErrorAction Stop | Out-Null

        Register-BackupTask -Name $script:BackupTaskName `
            -Launcher (Join-Path $script:InstallDirectory 'Run-WUD-SQLite-Backup-Hidden.vbs')
        $registered.Add($script:BackupTaskName)
        Register-RetentionTask -Name $script:RetentionTaskName `
            -Launcher (Join-Path $script:InstallDirectory 'Run-WUD-SQLite-Backup-Retention-Hidden.vbs')
        $registered.Add($script:RetentionTaskName)

        Test-Installation
        Write-Status 'INSTALL PASS. No WUD container, database, volume, Compose file, or existing task was modified.'
        Write-Status 'Daily schedule: SQLite backup 03:20, retention 03:40, Asia/Amman.'
        Write-Status 'Retention task runs Apply mode. Its deletion gates preserve the newest three verified backups, the state-referenced backup, and all unverified backups.'
    }
    catch {
        $rollbackBlocked = [Collections.Generic.List[string]]::new()
        $taskMap = @(
            @{ Name = $script:BackupTaskName; Launcher = (Join-Path $script:InstallDirectory 'Run-WUD-SQLite-Backup-Hidden.vbs') },
            @{ Name = $script:RetentionTaskName; Launcher = (Join-Path $script:InstallDirectory 'Run-WUD-SQLite-Backup-Retention-Hidden.vbs') }
        )
        foreach ($item in $taskMap) {
            $existing = Get-ExistingTask -Name $item.Name
            if ($null -eq $existing) { continue }
            if (Test-TaskOwned -Name $item.Name -LauncherPath $item.Launcher) {
                try {
                    Unregister-ScheduledTask -TaskName $item.Name -TaskPath '\' -Confirm:$false -ErrorAction Stop | Out-Null
                    Write-Status "PASS: rolled back package-owned task $($item.Name)."
                } catch {
                    $rollbackBlocked.Add($item.Name)
                    Write-Warning "Could not roll back task $($item.Name): $($_.Exception.Message)"
                }
            } else {
                $rollbackBlocked.Add($item.Name)
                Write-Warning "Task $($item.Name) remains because its action/principal ownership could not be proven."
            }
        }
        if ($rollbackBlocked.Count -eq 0 -and (Test-Path -LiteralPath $script:InstallDirectory)) {
            try { Remove-Item -LiteralPath $script:InstallDirectory -Recurse -Force -ErrorAction Stop }
            catch { Write-Warning "Could not remove package-owned install directory: $($_.Exception.Message)" }
        } elseif ($rollbackBlocked.Count -gt 0) {
            Write-Warning "Preserving the installation directory because task rollback is incomplete: $($rollbackBlocked -join ', ')"
        }
        if (Test-Path -LiteralPath $staging) {
            try { Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction Stop } catch {}
        }
        throw
    }
}


function Invoke-Update {
    if ([IO.Path]::GetFullPath($PSScriptRoot) -ieq [IO.Path]::GetFullPath($script:InstallDirectory)) {
        throw 'Run Update from the extracted Downloads package, not from the installed code directory.'
    }

    $sourceDirectory = Split-Path -Parent $PSCommandPath
    $sourceManifest = Assert-PayloadIntegrity -Directory $sourceDirectory
    if ([string]$sourceManifest.package -cne 'WUD SQLite Backup Automation Deployment V1.5.1') {
        throw 'Update source is not the expected V1.5.1 deployment package.'
    }

    $hostInfo = Assert-HostPrerequisites
    if (-not (Test-Path -LiteralPath $script:InstallDirectory -PathType Container) -or
        -not (Test-Path -LiteralPath $script:MarkerPath -PathType Leaf)) {
        throw 'An owned WUD SQLite automation installation is required before Update.'
    }

    # Verify the existing V1.2, V1.3, V1.4, or V1.5 deployment, owner marker,
    # task actions, principals, schedules, launchers, and all payload hashes.
    # V1.5.1 changes only the Discord sender name in the two SQLite-backup
    # notification producers. All unrelated WUD notification producers remain untouched.
    Test-Installation
    $oldManifest = Get-PayloadManifest -Directory $script:InstallDirectory
    $oldPackage = [string]$oldManifest.package
    if ($script:SupportedUpdateVersions -notcontains $oldPackage) {
        throw "Update accepts only a verified V1.2, V1.3, V1.4, or V1.5 installation. Found '$oldPackage'."
    }
    $oldVersionMatch = [regex]::Match($oldPackage, 'V(?<version>\d+\.\d+(?:\.\d+)?)$')
    if (-not $oldVersionMatch.Success) {
        throw "Could not determine the verified installed package version: $oldPackage"
    }
    $oldVersion = 'V' + $oldVersionMatch.Groups['version'].Value

    $oldWorkerEntries = @($oldManifest.files | Where-Object { [string]$_.name -ceq 'Invoke-WUD-SQLite-Backup.ps1' })
    if ($oldWorkerEntries.Count -ne 1) {
        throw "Existing $oldVersion manifest does not identify exactly one backup worker."
    }
    $oldWorkerHash = (Get-FileHash -LiteralPath (Join-Path $script:InstallDirectory 'Invoke-WUD-SQLite-Backup.ps1') -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($oldWorkerHash -cne ([string]$oldWorkerEntries[0].sha256).ToLowerInvariant()) {
        throw "Existing backup worker does not match its $oldVersion manifest. Update refused."
    }

    foreach ($taskName in @($script:BackupTaskName, $script:RetentionTaskName)) {
        $task = Get-ExistingTask -Name $taskName
        if ($null -eq $task -or $task.State -eq 'Running') {
            throw "Scheduled task is missing or currently running. Update refused: $taskName"
        }
    }

    $locks = [Collections.Generic.List[System.IDisposable]]::new()
    $updateId = [guid]::NewGuid().ToString('N')
    $staging = Join-Path $script:Root ('.SQLite-Backup-Automation.updating-' + $updateId)
    $deploymentBackupRoot = Join-Path $script:Root 'SQLite-Backup-Automation-Deployment-Backups'
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
    $deploymentBackup = Join-Path $deploymentBackupRoot ($oldVersion + '-to-V1.5.1-' + $stamp)
    $failedUpdate = Join-Path $deploymentBackupRoot ('V1.5.1-failed-' + $stamp)
    $oldMoved = $false

    try {
        # Use the production lock order. Holding all three prevents a worker,
        # coordinator, or managed update from entering while the code directory swaps.
        foreach ($lockName in @('coordinator.lock', 'managed-update.lock', 'sqlite-backup.lock')) {
            $lockPath = Join-Path $script:Root $lockName
            $locks.Add([IO.File]::Open(
                $lockPath,
                [IO.FileMode]::OpenOrCreate,
                [IO.FileAccess]::ReadWrite,
                [IO.FileShare]::None
            ))
            Write-Status "PASS: update lock acquired ($lockName)."
        }

        Test-Installation
        foreach ($taskName in @($script:BackupTaskName, $script:RetentionTaskName)) {
            $task = Get-ExistingTask -Name $taskName
            if ($null -eq $task -or $task.State -eq 'Running') {
                throw "Scheduled task changed state during update preflight. Update refused: $taskName"
            }
        }

        New-Item -ItemType Directory -Path $deploymentBackupRoot -Force -ErrorAction Stop | Out-Null
        Assert-NotReparsePoint -Path $deploymentBackupRoot
        New-Item -ItemType Directory -Path $staging -ErrorAction Stop | Out-Null
        Assert-NotReparsePoint -Path $staging

        foreach ($entry in @($sourceManifest.files)) {
            Copy-Item -LiteralPath (Join-Path $sourceDirectory ([string]$entry.name)) `
                -Destination (Join-Path $staging ([string]$entry.name)) -ErrorAction Stop
        }
        Copy-Item -LiteralPath (Join-Path $sourceDirectory $script:PayloadManifestName) `
            -Destination (Join-Path $staging $script:PayloadManifestName) -ErrorAction Stop

        New-HiddenLauncher -Path (Join-Path $staging 'Run-WUD-SQLite-Backup-Hidden.vbs') `
            -PowerShellPath $hostInfo.PowerShell `
            -ScriptPath (Join-Path $script:InstallDirectory 'Invoke-WUD-SQLite-Backup.ps1')
        New-HiddenLauncher -Path (Join-Path $staging 'Run-WUD-SQLite-Backup-Retention-Hidden.vbs') `
            -PowerShellPath $hostInfo.PowerShell `
            -ScriptPath (Join-Path $script:InstallDirectory 'Invoke-WUD-SQLite-Backup-Retention-Scheduled.ps1')

        $marker = Get-Content -LiteralPath $script:MarkerPath -Raw -ErrorAction Stop |
            ConvertFrom-Json -AsHashtable -ErrorAction Stop
        $manifestHash = (Get-FileHash -LiteralPath (Join-Path $staging $script:PayloadManifestName) -Algorithm SHA256).Hash.ToLowerInvariant()
        $marker['payload_manifest_sha256'] = $manifestHash
        $marker['powershell_path'] = $hostInfo.PowerShell
        $marker['updated_utc'] = [datetime]::UtcNow.ToString('o')
        $marker['package_version'] = 'V1.5.1'
        $marker['launchers'] = @{
            backup_sha256 = (Get-FileHash -LiteralPath (Join-Path $staging 'Run-WUD-SQLite-Backup-Hidden.vbs') -Algorithm SHA256).Hash.ToLowerInvariant()
            retention_sha256 = (Get-FileHash -LiteralPath (Join-Path $staging 'Run-WUD-SQLite-Backup-Retention-Hidden.vbs') -Algorithm SHA256).Hash.ToLowerInvariant()
        }
        Set-Content -LiteralPath (Join-Path $staging 'deployment-owner.json') `
            -Value (ConvertTo-Json -InputObject $marker -Depth 10) -Encoding utf8NoBOM

        $null = Assert-PayloadIntegrity -Directory $staging
        if (-not (Test-Path -LiteralPath (Join-Path $staging 'Invoke-WUD-SQLite-Backup.ps1') -PathType Leaf)) {
            throw 'Updated backup worker is missing from staging.'
        }

        Move-Item -LiteralPath $script:InstallDirectory -Destination $deploymentBackup -ErrorAction Stop
        $oldMoved = $true
        Move-Item -LiteralPath $staging -Destination $script:InstallDirectory -ErrorAction Stop

        try {
            Test-Installation
        }
        catch {
            $verificationError = $_.Exception.Message
            if (Test-Path -LiteralPath $script:InstallDirectory) {
                Move-Item -LiteralPath $script:InstallDirectory -Destination $failedUpdate -ErrorAction Stop
            }
            Move-Item -LiteralPath $deploymentBackup -Destination $script:InstallDirectory -ErrorAction Stop
            $oldMoved = $false
            throw "V1.5.1 read-back failed and $oldVersion was restored. Verification error: $verificationError"
        }

        Write-Status "UPDATE PASS. V1.5.1 worker and package payload installed and independently read back from $oldVersion."
        Write-Status 'Scheduled task registrations and their launch paths were preserved without modification.'
        Write-Status "$oldVersion rollback copy retained at: $deploymentBackup"
        Write-Status 'No backup database, backup-state, backup directory, WUD container, or Docker volume was changed.'
    }
    catch {
        if ($oldMoved -and (Test-Path -LiteralPath $deploymentBackup)) {
            try {
                if (Test-Path -LiteralPath $script:InstallDirectory) {
                    Move-Item -LiteralPath $script:InstallDirectory -Destination $failedUpdate -ErrorAction Stop
                }
                Move-Item -LiteralPath $deploymentBackup -Destination $script:InstallDirectory -ErrorAction Stop
                Write-Status "PASS: previous $oldVersion installation restored after update failure."
            }
            catch {
                throw "Update failed and automatic $oldVersion restoration also failed. Preserve rollback directory '$deploymentBackup'. Error: $($_.Exception.Message)"
            }
        }
        throw
    }
    finally {
        if (Test-Path -LiteralPath $staging) {
            Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
        }
        for ($i = $locks.Count - 1; $i -ge 0; $i--) {
            try { $locks[$i].Dispose() } catch {}
        }
    }
}

function Invoke-Uninstall {
    if ([IO.Path]::GetFullPath($PSScriptRoot) -ieq [IO.Path]::GetFullPath($script:InstallDirectory)) {
        throw 'Run Uninstall from the extracted Downloads package, not from the installed code directory.'
    }
    if (-not (Test-Path -LiteralPath $script:MarkerPath -PathType Leaf)) {
        throw 'Deployment ownership marker is missing. Refusing to unregister tasks or remove files.'
    }
    Assert-NotReparsePoint -Path $script:InstallDirectory
    Assert-NotReparsePoint -Path $script:MarkerPath
    $marker = Get-Content -LiteralPath $script:MarkerPath -Raw -ErrorAction Stop |
        ConvertFrom-Json -AsHashtable -ErrorAction Stop
    if ($marker.schema -ne 1 -or $marker.install_path -cne $script:InstallDirectory -or
        $marker.backup_task -cne $script:BackupTaskName -or $marker.retention_task -cne $script:RetentionTaskName -or
        [string]::IsNullOrWhiteSpace([string]$marker.payload_manifest_sha256) -or
        [string]$marker.owner_sid -cne (Get-CurrentUserSid)) {
        throw 'Deployment ownership marker mismatch. Uninstall refused.'
    }
    $installedManifestHash = (Get-FileHash -LiteralPath (Join-Path $script:InstallDirectory $script:PayloadManifestName) -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($installedManifestHash -cne ([string]$marker.payload_manifest_sha256).ToLowerInvariant()) {
        throw 'Payload manifest hash mismatch. Uninstall refused.'
    }
    Assert-LauncherIntegrity -Marker $marker
    $taskMap = @(
        @{ Name = $script:BackupTaskName; Launcher = (Join-Path $script:InstallDirectory 'Run-WUD-SQLite-Backup-Hidden.vbs') },
        @{ Name = $script:RetentionTaskName; Launcher = (Join-Path $script:InstallDirectory 'Run-WUD-SQLite-Backup-Retention-Hidden.vbs') }
    )
    foreach ($item in $taskMap) {
        $task = Get-ExistingTask -Name $item.Name
        if ($null -eq $task) { continue }
        if (-not (Test-TaskOwned -Name $item.Name -LauncherPath $item.Launcher)) {
            throw "Task no longer matches this package. Refusing to remove it: $($item.Name)"
        }
        if ($task.State -eq 'Running') { throw "Task is currently running. Wait, then retry uninstall: $($item.Name)" }
    }
    foreach ($item in $taskMap) {
        if ($null -ne (Get-ExistingTask -Name $item.Name)) {
            Unregister-ScheduledTask -TaskName $item.Name -TaskPath '\' -Confirm:$false -ErrorAction Stop | Out-Null
            Write-Status "PASS: removed package-owned scheduled task $($item.Name)."
        }
    }
    Assert-NotReparsePoint -Path $script:InstallDirectory
    Remove-Item -LiteralPath $script:InstallDirectory -Recurse -Force -ErrorAction Stop
    if (Test-Path -LiteralPath $script:InstallDirectory) { throw 'Install directory removal could not be verified.' }
    Write-Status 'UNINSTALL PASS. Backup databases, backup-state, logs, and existing recovery-retention task were left untouched.'
}

try {
    switch ($Action) {
        'Plan' {
            $hostInfo = Assert-HostPrerequisites
            $sourceDirectory = Split-Path -Parent $PSCommandPath
            $sourceManifest = Assert-PayloadIntegrity -Directory $sourceDirectory
            if (Test-Path -LiteralPath $script:InstallDirectory) {
                if (-not (Test-Path -LiteralPath $script:MarkerPath -PathType Leaf)) {
                    throw 'Install directory exists without a package ownership marker.'
                }
                Test-Installation
                $installedManifest = Get-PayloadManifest -Directory $script:InstallDirectory
                $installedPackage = [string]$installedManifest.package
                if ([string]$sourceManifest.package -ceq 'WUD SQLite Backup Automation Deployment V1.5.1' -and
                    $script:SupportedUpdateVersions -contains $installedPackage) {
                    Write-Status "PASS: existing $installedPackage installation verified. V1.5.1 update is available."
                    Write-Status 'Run this package installer with -Action Update to perform the lock-protected code-only update.'
                } elseif ($installedPackage -ceq [string]$sourceManifest.package) {
                    Write-Status 'Already installed and verified at the package version supplied. No changes needed.'
                } else {
                    throw "Installed package '$installedPackage' is not a supported V1.5.1 update baseline."
                }
            } else {
                foreach ($taskName in @($script:BackupTaskName,$script:RetentionTaskName)) {
                    if ($null -ne (Get-ExistingTask -Name $taskName)) {
                        throw "Scheduled task already exists outside this package installation: $taskName"
                    }
                }
                Write-Status "PASS: prerequisites and payload integrity verified. PowerShell=$($hostInfo.PowerShell)"
                Write-Status "Planned install directory: $script:InstallDirectory"
                Write-Status "Planned tasks: $script:BackupTaskName at $script:BackupTime and $script:RetentionTaskName at $script:RetentionTime (Asia/Amman)."
            }
            Write-Status 'PLAN ONLY: no files, tasks, containers, volumes, databases or backup directories were changed.'
        }
        'Install' { Invoke-Install }
        'Update' { Invoke-Update }
        'Verify' { Test-Installation }
        'Uninstall' { Invoke-Uninstall }
    }
}
catch {
    Write-Error "WUD SQLite backup automation ${Action} failed: $($_.Exception.Message)"
    exit 1
}
