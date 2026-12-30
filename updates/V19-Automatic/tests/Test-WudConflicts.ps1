#requires -Version 7.5
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$file = Join-Path $PSScriptRoot 'WudConflicts.ps1'
if (!(Test-Path $file)) { $file = Join-Path $PSScriptRoot '..\readiness\WudConflicts.ps1' }
. $file
# The automatic and dashboard entry points must use the same reviewed launcher.
& {
    $review = Get-ReviewedAwacPins
    $launcher = 'Controller\Start-AWACController.ps1'
    foreach ($name in $launcher,'Mobile\awac-mobile-host.exe','Desktop\Client\bridge.py','Desktop\Client\win_pipe.py',
        'Controller\state\production_host_hlv.py') {
        if ($review[$name] -cnotmatch '^[0-9A-F]{64}$') { throw "AWAC dependency missing: $name" }
    }
    function Get-FileHash($Path) {
        if ($Path -cne "C:\Program Files\HomeLab\AWAC\$launcher") { throw 'Unexpected launcher path' }
        @{Hash=$actual}
    }
    $actual = $review[$launcher]
    if (!(Test-AiRelease)) { throw 'Reviewed controller refused' }
    $actual = '0' * 64
    if (Test-AiRelease) { throw 'Unknown controller accepted' }
}
function Test-ReviewedMobileHost { return $false }
function Assert-Conflict($container, $taskPath, $name, $expected, $state='Running') {
    $task = [pscustomobject]@{TaskName=$name; TaskPath=$taskPath; State=$state}
    $actual = Test-WudConflict $task (Get-WudScope $container)
    if ($actual -ne $expected) { throw "Unexpected conflict for $container and $name ($state)" }
}
$hevc = '\HomeLab\Media\HEVC\'
$awac = '\HomeLab\Applications\AWAC\'
foreach ($job in 'CoordinateEncoding','CleanTorrents') {
    foreach ($name in 'local-uptime-kuma','open-webui','photoprism','local-audiobookshelf','ollama') {
        Assert-Conflict $name $hevc $job $false
    }
    foreach ($name in 'local-sonarr','qbittorrent','unknown') {
        Assert-Conflict $name $hevc $job $true Queued
        Assert-Conflict $name $hevc $job $false Ready
    }
}
Assert-Conflict nextcloud-aio-mastercontainer $hevc ConvertNextcloudMedia $true
Assert-Conflict local-uptime-kuma $awac ReleaseGamingMemory $false
Assert-Conflict open-webui $awac ReleaseGamingMemory $true
Assert-Conflict local-uptime-kuma '\HomeLab\Docker\Maintenance\' CompactVirtualDisk $true
Assert-Conflict local-uptime-kuma '\HomeLab\Docker\Networking\' MaintainSharedNetwork $true
Assert-Conflict local-uptime-kuma '\HomeLab\Docker\WUD\' RecoverRegistry $true
foreach ($case in @(
    @('Maintenance tasks active: CleanTorrents, CoordinateEncoding','CoordinateEncoding'),
    @('Maintenance tasks active: CleanTorrents','CleanTorrents'),
    @('Update lock busy','UpdateInProgress'),
    @('Deployment integrity guard rejected current state.','IntegrityDrift')
)) {
    $code = Get-WudBlockExit $case[0]
    if ($WudBlockCodes[$code] -cne $case[1]) { throw 'Dashboard reason mismatch' }
}
if ((Get-WudBlockExit 'Unverified outcome') -ne 1) { throw 'Unknown errors must remain unverified' }
$current = [pscustomobject]@{Container='open-webui'; Health='healthy'; Status='UpstreamUnchanged'; Candidate=$null}
if (!(Test-CurrentWebUI @($current))) { throw 'Current WebUI not recognized' }
if ((Test-CurrentWebUI @()) -or (Test-CurrentWebUI @($current,$current))) { throw 'Ambiguous inventory accepted' }
foreach ($changed in @(@('Health','unhealthy'),@('Status','CheckFailed'),@('Candidate','pending'),@('Container','other'))) {
    $row = $current.PSObject.Copy()
    $row.($changed[0]) = $changed[1]
    if (Test-CurrentWebUI @($row)) { throw "Standby hid a changed $($changed[0])" }
}
if (Test-WhisperStandby $PSScriptRoot ([datetime]::UtcNow) 'Dispatcher failed') { throw 'Unrelated failure accepted' }
# Use a time inside the former blackout and exercise both authorization lengths.
& {
    $nowForTest = [datetime]'2026-12-30T16:15:00'
    function Get-Date { $nowForTest }
    function Get-ScheduledTask { $jobs }
    function Get-ScheduledTaskInfo($InputObject) { $InputObject }
    function New-JobCase($Path,$Name,$Minutes,$State='Ready') {
        [pscustomobject]@{TaskPath=$Path; TaskName=$Name; State=$State; NextRunTime=$nowForTest.AddMinutes($Minutes)}
    }
    $wud = '\HomeLab\Docker\WUD\'
    $jobs = @(
        New-JobCase $awac StartMobileHost 1
        New-JobCase $awac ReleaseGamingMemory 2
        New-JobCase $awac MaintainWhisperSubsMonitoring 0 Running
        New-JobCase $wud BackupDatabase 5 Disabled
        New-JobCase $wud RecoverRegistry -2
        New-JobCase $hevc CoordinateEncoding 4
    )
    Assert-WudNoConflict AI open-webui
    Assert-WudNoConflict Independent local-uptime-kuma
    $jobs += New-JobCase $wud RecoverRegistry 30
    $found = @(Get-WudConflicts AI open-webui)
    if ($found.Count -ne 1 -or $found[0] -cne 'RecoverRegistry scheduled 2026-12-30 16:45:00') { throw 'Missing upcoming registry work' }
    $caught = $false
    try { Assert-WudNoConflict AI open-webui } catch {
        if ($WudBlockCodes[(Get-WudBlockExit $_.Exception.Message)] -cne 'UpcomingMaintenance') { throw }
        $caught = $true
    }
    if (!$caught) { throw 'Upcoming maintenance did not block' }
    $jobs = @(New-JobCase $hevc MaintainStaging 15)
    Assert-WudNoConflict Media local-lidarr
    if (!(Get-WudConflicts Media local-sonarr)) { throw 'Staging uses Sonarr' }
    $jobs = @(New-JobCase $hevc CoordinateEncoding 16)
    Assert-WudNoConflict Media local-sonarr
    $jobs = @(New-JobCase $wud BackupDatabase 31)
    Assert-WudNoConflict AI open-webui
    $jobs += New-JobCase $hevc CoordinateEncoding 1 Queued
    if ((Get-WudConflicts Media local-sonarr) -ne 'CoordinateEncoding') { throw 'Queued job did not take precedence' }
}
'PASS: conflict scope, scheduled overlaps, shared locks, public reason codes and standby rules'
