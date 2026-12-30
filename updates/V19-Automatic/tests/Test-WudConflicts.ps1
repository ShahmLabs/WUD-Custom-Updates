#requires -Version 7.5
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$file = Join-Path $PSScriptRoot 'WudConflicts.ps1'
if (!(Test-Path $file)) { $file = Join-Path $PSScriptRoot '..\readiness\WudConflicts.ps1' }
. $file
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
'PASS: conflict scope, queued tasks, shared locks and public reason codes'
