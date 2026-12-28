#requires -Version 7.0
[CmdletBinding()]
param()
$ErrorActionPreference='Stop'
$root='D:\Docker\Maintenance\WUD-Custom-Updates'
$compose='D:\Docker\Compose\wud'
$stamp=Get-Date -Format yyyyMMdd-HHmmss-fff
$out=Join-Path ([Environment]::GetFolderPath('Desktop')) "WUD-V16-Scan-$stamp"
New-Item -ItemType Directory -Path $out | Out-Null
$results=[Collections.Generic.List[object]]::new()
function Save-Evidence([string]$Name,$Data){ConvertTo-Json -InputObject $Data -Depth 35 | Set-Content -LiteralPath (Join-Path $out $Name) -Encoding utf8}
function Invoke-Check([string]$Name,[scriptblock]$Probe){try{ & $Probe; $results.Add(@{Name=$Name;Status='COLLECTED'});Write-Host "PASS: $Name" -ForegroundColor Green }catch{$results.Add(@{Name=$Name;Status='REVIEW';ErrorType=$_.Exception.GetType().Name});Write-Host "REVIEW: $Name" -ForegroundColor Yellow}}
function Read-JsonFile([string]$Path){Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable}
function Safe-Value($Value){
 if($null -eq $Value){return $null}
 $s=[string]$Value
 if($s -match '^(?:sha256:[a-f0-9]{64}|[a-zA-Z0-9][a-zA-Z0-9._/+:-]{0,199})$' -and $s -notmatch '(?i)token|secret|password|bearer|://|authorization|apikey'){return $s}
 return '[omitted]'
}
function Get-ErrorCategory([string]$Message){
 if($Message -match '(?i)\b429\b|rate.limit|too many requests'){return 'RateLimit'}
 if($Message -match '(?i)\b401\b|unauthorized'){return 'Unauthorized'}
 if($Message -match '(?i)\b403\b|forbidden'){return 'Forbidden'}
 if($Message -match '(?i)\b404\b|manifest unknown|not found'){return 'NotFound'}
 if($Message -match '(?i)\b50[0-4]\b'){return 'ServerError'}
 if($Message -match '(?i)timeout|ETIMEDOUT|timed out'){return 'Timeout'}
 if($Message -match '(?i)ENOTFOUND|EAI_AGAIN|DNS'){return 'DNS'}
 if($Message -match '(?i)certificate|TLS|SSL'){return 'TLS'}
 if($Message -match '(?i)ECONNRESET|ECONNREFUSED|socket hang up'){return 'Connection'}
 return 'Unclassified'
}
function Get-LogRows($Lines,$Names){
 foreach($line in $Lines){
  $s=[string]$line
  if($s -notmatch '(?i)error|fail|429|rate.limit|Cron finished|withheld|authorization|open-webui|rejected|rollback'){continue}
  $matched=@(foreach($n in $Names){if($s -match ('(?<![\w-])'+[regex]::Escape($n)+'(?![\w-])')){$n}})
  $registry=if($s -match '(?i)\b(lscr|hub|ghcr|quay)\.public\b'){$Matches[0]}else{$null}
  $ts=if($s -match '^\d{4}-\d\d-\d\dT[0-9:.]+Z'){$Matches[0]}else{$null}
  $event=if($s -match 'Cron finished'){'ScanCompleted'}elseif($s -match 'Automatic update withheld'){'AutomaticWithheld'}elseif($s -match 'authorization absent'){'AuthorizationAbsent'}elseif($s -match '(?i)rollback'){'Rollback'}elseif($s -match '(?i)rejected'){'Rejected'}else{'Diagnostic'}
  [ordered]@{Timestamp=$ts;Containers=$matched;Registry=$registry;Event=$event;Category=(Get-ErrorCategory $s)}
 }
}
$names=@(& docker.exe --context desktop-linux ps -a --format '{{.Names}}')
if($LASTEXITCODE -ne 0 -or !$names.Count){throw 'Docker inventory unavailable'}
Invoke-Check 'Registry inventory and update policy' {
 $rows=@(Read-JsonFile (Join-Path $root 'registry-status.json'))
 $policy=@(Read-JsonFile (Join-Path $root 'update-policy.json'))
 Save-Evidence 'RegistryInventory.json' @{
 ModifiedUtc=(Get-Item -LiteralPath (Join-Path $root 'registry-status.json')).LastWriteTimeUtc
 Rows=@(foreach($r in $rows){@{Container=(Safe-Value $r.Container);Health=(Safe-Value $r.Health);Mode=(Safe-Value $r.Mode);Source=(Safe-Value $r.Source);Status=(Safe-Value $r.Status);RemoteDigest=(Safe-Value $r.RemoteDigest);ErrorCategory=if($r.Error){Get-ErrorCategory ([string]$r.Error)}else{$null}}})
 Policy=@(foreach($p in $policy){@{Container=(Safe-Value $p.Container);Mode=(Safe-Value $p.Mode);Source=(Safe-Value $p.Source)}})
 }
}
Invoke-Check 'Authorization and breaker state' {
 $path=Join-Path $root 'production-deployment-approved.json'
 $a=if(Test-Path -LiteralPath $path){Read-JsonFile $path}else{@{}}
 Save-Evidence 'Authorization.json' @{Present=(Test-Path -LiteralPath $path);Schema=$a.Schema;Enabled=($a.Enabled -is [bool] -and $a.Enabled);AutomaticOpenWebUI=($a.AutomaticOpenWebUI -is [bool] -and $a.AutomaticOpenWebUI);ExpiresUtc=$a.ExpiresUtc;BreakerPresent=(Test-Path -LiteralPath (Join-Path $root 'deployment-blocked.json'));BridgeEnabledMarkerPresent=(Test-Path -LiteralPath (Join-Path $root 'manual-bridge\enabled.json'))}
}
Invoke-Check 'Current WUD API per-container errors' {
 $cred=Import-Clixml -LiteralPath (Join-Path $compose 'State\Registry-Recovery\wud-token.dpapi.xml')
 $bearer=if($cred -is [securestring]){[Net.NetworkCredential]::new('',$cred).Password}elseif($cred -is [pscredential]){$cred.GetNetworkCredential().Password}elseif($cred -is [string]){$cred}else{throw 'Unsupported credential format'}
 try{$api=Invoke-RestMethod -Method Get -Uri 'http://127.0.0.1:4302/api/containers' -Headers @{Authorization="Bearer $bearer"} -TimeoutSec 20 -ErrorAction Stop}finally{Remove-Variable bearer,cred -ErrorAction SilentlyContinue}
 $rows=@(foreach($item in $api){if($item -is [array]){foreach($entry in $item){$entry}}else{$item}})
 Save-Evidence 'DashboardErrors.json' @(foreach($r in $rows){$err=if($null -ne $r.error){ConvertTo-Json -InputObject $r.error -Depth 8 -Compress}else{''};@{Name=(Safe-Value (([string]$r.name).TrimStart('/')));Registry=(Safe-Value $r.image.registry.name);Image=(Safe-Value $r.image.name);CurrentTag=(Safe-Value $r.image.tag.value);ResultTag=(Safe-Value $r.result.tag);UpdateAvailable=$r.updateAvailable;ErrorPresent=($null -ne $r.error);ErrorCategory=if($err){Get-ErrorCategory $err}else{$null}}})
}
Invoke-Check 'WUD and watcher log attribution' {
 foreach($name in @('wud','wud-test-discord-watcher')){
 $lines=@(& docker.exe --context desktop-linux logs --timestamps --since 48h --tail 15000 $name 2>&1)
 if($LASTEXITCODE -ne 0){throw 'Docker log read failed'}
 Save-Evidence "$name-events.json" @(Get-LogRows $lines $names)
 }
}
Invoke-Check 'Coordinator history and Open WebUI gating' {
 $files=@(Get-ChildItem -LiteralPath (Join-Path $root 'coordinator-runs') -File | Where-Object Name -match '^\d{8}-\d{6}-\d{3}\.(log|plan\.json)$' | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 40)
 $history=@(foreach($file in $files){if($file.Name -like '*.plan.json'){$rows=@(Read-JsonFile $file.FullName);@{File=$file.Name;Rows=@(foreach($r in $rows){@{Container=(Safe-Value $r.Container);Health=(Safe-Value $r.Health);Status=(Safe-Value $r.Status);Route=(Safe-Value $r.Route);Candidate=(Safe-Value $r.Candidate)}})}}else{@{File=$file.Name;Events=@(Get-LogRows @(Get-Content -LiteralPath $file.FullName -Tail 5000) $names)}}})
 Save-Evidence 'CoordinatorHistory.json' $history
}
Invoke-Check 'Open WebUI deployed image' {
 $raw= & docker.exe --context desktop-linux inspect open-webui --format '{{.Image}} {{.Config.Image}} {{.State.Health.Status}}'
 if($LASTEXITCODE -ne 0){throw 'Inspect failed'}
 $im= & docker.exe --context desktop-linux inspect open-webui --format '{{.Image}}'
 if($LASTEXITCODE -ne 0){throw 'Inspect failed'}
 $digests= & docker.exe --context desktop-linux image inspect $im --format '{{json .RepoDigests}}'
 if($LASTEXITCODE -ne 0){throw 'Image inspect failed'}
 Save-Evidence 'OpenWebUI.json' @{Inspect=($raw -join ' ');RepoDigests=@($digests | ConvertFrom-Json)}
}
Invoke-Check 'Scheduled task outcomes' {
 Save-Evidence 'Tasks.json' @(foreach($task in Get-ScheduledTask | Where-Object TaskName -match 'WUD|AWAC - Controller'){$info=$task | Get-ScheduledTaskInfo;@{Name=$task.TaskName;State=[string]$task.State;Enabled=$task.Settings.Enabled;LastRun=$info.LastRunTime;LastResult=$info.LastTaskResult;NextRun=$info.NextRunTime}})
}
Invoke-Check 'Scan and delivery receipts' {
 $folder=Join-Path $compose 'event-watcher\state'
 Save-Evidence 'Receipts.json' @(foreach($name in @('kuma-scan.json','kuma-delivery.json')){$path=Join-Path $folder $name;if(Test-Path -LiteralPath $path){$r=Read-JsonFile $path;@{File=$name;ScanId=$r.scan_id;Watched=$r.watched;Errors=$r.errors;GenuineErrors=$r.genuine_errors;RateLimitErrors=$r.rate_limit_errors;Status=$r.status;ModifiedUtc=(Get-Item -LiteralPath $path).LastWriteTimeUtc}}})
}
Save-Evidence 'Summary.json' @{CapturedAt=(Get-Date).ToString('o');ProductionModified=$false;RegistryRequestsIssued=$false;Checks=$results.ToArray();HistoricalLogRetentionMayBeIncomplete=$true}
$files=@(Get-ChildItem -LiteralPath $out -File | ForEach-Object FullName)
Compress-Archive -LiteralPath $files -DestinationPath "$out.zip" -CompressionLevel Optimal
Write-Host "EVIDENCE: $out.zip" -ForegroundColor Cyan
$results | ForEach-Object {[pscustomobject]$_} | Format-Table Name,Status
