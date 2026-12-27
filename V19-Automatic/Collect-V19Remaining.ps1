#requires -Version 7.5
$ErrorActionPreference='Stop'
$root='D:\Docker\Maintenance\WUD-Custom-Updates'
$stamp=Get-Date -Format yyyyMMdd-HHmmss-fff
$report=Join-Path ([Environment]::GetFolderPath('Desktop')) "WUD-V19-Remaining-$stamp.json"
$health=@(foreach($name in @('wud','local-uptime-kuma','open-webui')){
    $text=& docker.exe --context desktop-linux container inspect $name
    if($LASTEXITCODE -ne 0){throw "Inspect failed: $name"}
    $c=@(ConvertFrom-Json -InputObject ($text -join "`n") -AsHashtable)[0]
    [ordered]@{Name=$name;Image=$c.Image;Health=$c.State.Health.Status;Probe=$c.Config.Healthcheck;ConfigFiles=$c.Config.Labels['com.docker.compose.project.config_files'];Project=$c.Config.Labels['com.docker.compose.project'];Service=$c.Config.Labels['com.docker.compose.service'];Memory=$c.HostConfig.Memory;MemorySwap=$c.HostConfig.MemorySwap}
})
$task=Get-ScheduledTask -TaskName 'Custom - WUD - Automatic Update Coordinator V19' -TaskPath '\' -ErrorAction SilentlyContinue
$info=if($task){Get-ScheduledTaskInfo -TaskName $task.TaskName -TaskPath $task.TaskPath}else{$null}
$sourcePaths=@('D:\Docker\Maintenance\Notification-ServiceAPI\serviceapi_bridge.py','D:\Docker\Maintenance\Notification-ServiceAPI\wud_serviceapi_embed.py','D:\Docker\Compose\wud\event-watcher\watcher.rich.py','D:\Docker\Compose\wud\event-watcher\watcher.custom.py')
$sources=@(foreach($path in $sourcePaths){[ordered]@{Path=$path;SHA256=(Get-FileHash -LiteralPath $path).Hash}})
$result=[ordered]@{CapturedUtc=[datetimeoffset]::UtcNow.ToString('o');Healthchecks=$health;Task=if($task){[ordered]@{State=[string]$task.State;Enabled=$task.Settings.Enabled;LastRun=$info.LastRunTime;LastResult=$info.LastTaskResult;NextRun=$info.NextRunTime}}else{$null};NotificationSources=$sources;GlobalApprovalPresent=(Test-Path -LiteralPath (Join-Path $root 'production-deployment-approved.json'));BreakerPresent=(Test-Path -LiteralPath (Join-Path $root 'deployment-blocked.json'))}
$result|ConvertTo-Json -Depth 20|Set-Content -LiteralPath $report -Encoding utf8
Write-Host "REPORT: $report"
