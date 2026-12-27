[CmdletBinding()]
param(
 [ValidateSet('Install','Scan','Preflight','Deploy','CustomPreflight','SafetyTest','IntegrationTest','NotificationTest','PushVerificationTest')][string]$Action='Scan',
 [string]$Container,
 [string]$CandidateImage,
 [switch]$ConfirmDeploy
)
$ErrorActionPreference='Stop'
$root='D:\Docker\Maintenance\WUD-Custom-Updates'
$mapPath='D:\Docker\Maintenance\Canonical-Docker-Deploy\deployment-map.json'
function Invoke-ManagedDocker([string[]]$a){
 # No unbounded Docker CLI calls. A timed-out mutation is uncertain on the daemon side.
 $readOnly=($a[0] -eq 'ps' -or ($a[0] -in @('container','image') -and $a[1] -eq 'inspect') -or ($a[0] -eq 'buildx' -and $a[1] -eq 'imagetools' -and $a[2] -eq 'inspect') -or ($a[0] -eq 'compose' -and 'config' -in $a) -or ($a[0] -eq 'exec' -and $a[1] -eq 'local-uptime-kuma' -and 'sqlite3' -in $a -and '-readonly' -in $a))
 $seconds=if($a[0] -eq 'run'){1800}elseif($a[0] -eq 'compose' -and -not $readOnly){300}elseif($a[0] -eq 'buildx'){180}elseif($a[0] -eq 'stop'){120}else{60}
 $psi=[Diagnostics.ProcessStartInfo]::new()
 $psi.FileName=(Get-Command docker.exe -CommandType Application | Select-Object -First 1).Source
 $psi.UseShellExecute=$false;$psi.CreateNoWindow=$true;$psi.RedirectStandardOutput=$true;$psi.RedirectStandardError=$true
 foreach($arg in $a){$psi.ArgumentList.Add($arg)}
 $proc=[Diagnostics.Process]::new();$proc.StartInfo=$psi
 try{
  if(-not $proc.Start()){throw 'Docker process start failed'}
  $stdout=$proc.StandardOutput.ReadToEndAsync();$stderr=$proc.StandardError.ReadToEndAsync()
  $done=$proc.WaitForExit($seconds*1000)
  if(-not $done -or -not [Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($stdout,$stderr),5000)){
   try{if(-not $proc.HasExited){$proc.Kill($true);$null=$proc.WaitForExit(5000)}}catch{}
   if(-not $readOnly){throw "WUD_MUTATION_TIMEOUT: Docker $($a[0]) exceeded deadline; daemon operation may still be active"}
   throw "Docker read-only command timed out: $($a[0])"
  }
  if($proc.ExitCode -ne 0){throw "Docker command failed: $($a[0]) $($a[1]) (exit $($proc.ExitCode))"}
  return $stdout.Result.TrimEnd([char[]]@("`r","`n"))
 }finally{$proc.Dispose()}
}
function Get-ManagedDockerJson([string[]]$a){ConvertFrom-Json -InputObject (Invoke-ManagedDocker $a) -AsHashtable -Depth 100}
function Get-ManagedContainerInspect([string]$n){@(Get-ManagedDockerJson @('container','inspect',$n))[0]}
function Get-ManagedImageInspect([string]$n){@(Get-ManagedDockerJson @('image','inspect',$n))[0]}
function WriteJson($v,[string]$path){ConvertTo-Json -InputObject $v -Depth 100 | Set-Content -LiteralPath "$path.tmp" -Encoding utf8; Move-Item -LiteralPath "$path.tmp" -Destination $path -Force}
# WUD_RETRY_GUARD_V1: append-only attempt reservations, guarded by managed-update.lock.
function Get-ManagedRetryKey([string]$value){
 [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($value)))
}
function Get-ManagedRetryHistory {
 $journal=Join-Path $root 'attempt-journal'
 if(-not (Test-Path -LiteralPath $journal -PathType Container)){throw 'Attempt journal missing; fail closed'}
 if((Get-Item -LiteralPath $journal).Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'Attempt journal is a reparse point'}
 foreach($f in Get-ChildItem -LiteralPath $journal -File -Force){
  if($f.Name -notmatch '^[0-9A-F]{64}-[0-9a-f]{32}\.json$' -or ($f.Attributes -band [IO.FileAttributes]::ReparsePoint)){throw 'Unexpected attempt journal file; review required'}
  $j=Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json -AsHashtable
  if($j.Schema -ne 1 -or $j.Container -notin @('local-sonarr','local-prowlarr','qbittorrent','open-webui') -or $j.CandidateImage -notmatch '@sha256:[a-f0-9]{64}$' -or $j.CandidateId -notmatch '^sha256:[a-f0-9]{64}$'){throw 'Invalid attempt reservation'}
  $expected=Get-ManagedRetryKey ($j.Container+'|'+$j.CandidateId)
  if(-not $f.Name.StartsWith($expected+'-')){throw 'Attempt journal key mismatch'}
  $receiptRoot=[IO.Path]::GetFullPath((Join-Path $root 'managed-receipts'))+[IO.Path]::DirectorySeparatorChar
  $receipt=[IO.Path]::GetFullPath([string]$j.Receipt)
  if(-not $receipt.StartsWith($receiptRoot,[StringComparison]::OrdinalIgnoreCase) -or [IO.Path]::GetFileName($receipt) -ne 'receipt.json'){throw 'Invalid receipt reference'}
  if(-not (Test-Path -LiteralPath $receipt -PathType Leaf)){throw 'Interrupted deployment reservation; manual reconciliation required'}
  $r=Get-Content -LiteralPath $receipt -Raw | ConvertFrom-Json -AsHashtable
  if($r.Container -cne $j.Container -or $r.Candidate -cne $j.CandidateId -or $r.Status -notin @('Healthy','RollbackHealthy')){throw "Unresolved deployment attempt for $($j.Container); manual reconciliation required"}
  [pscustomobject]@{Key=$expected;Container=$j.Container;CandidateImage=$j.CandidateImage;ApprovalHash=$j.ApprovalHash;Status=$r.Status;FinishedUtc=(Get-Item -LiteralPath $receipt).LastWriteTimeUtc}
 }
}
function Assert-ManagedRetryAllowed([string]$name,[string]$candidateId,[string]$approvalHash,[bool]$automatic){
 $history=@(Get-ManagedRetryHistory)
 $key=Get-ManagedRetryKey ($name+'|'+$candidateId)
 $attempts=@($history | Where-Object Key -ceq $key | Sort-Object FinishedUtc)
 if(@($attempts | Where-Object Status -eq 'Healthy').Count){throw 'Candidate previously deployed successfully; new candidate required'}
 if($attempts.Count -ge 3){throw 'Candidate quarantined: maximum three deployment attempts reached'}
 if($attempts.Count){
  $delay=if($attempts.Count -eq 1){30}else{120}
  $next=$attempts[-1].FinishedUtc.AddMinutes($delay)
  if([datetime]::UtcNow -lt $next){throw "Candidate cooling down until $($next.ToString('o'))"}
 }
 if(-not $automatic -and @($history | Where-Object {$_.Key -ceq $key -and $_.ApprovalHash -ceq $approvalHash}).Count){throw 'Manual approval already consumed; fresh explicit approval required'}
}
function Reserve-ManagedAttempt([string]$name,[string]$candidate,[string]$candidateId,[string]$approvalHash,[string]$receipt){
 $key=Get-ManagedRetryKey ($name+'|'+$candidateId)
 $file=Join-Path (Join-Path $root 'attempt-journal') ($key+'-'+[guid]::NewGuid().ToString('N')+'.json')
 $value=@{Schema=1;Container=$name;CandidateImage=$candidate;CandidateId=$candidateId;ApprovalHash=$approvalHash;Receipt=$receipt;StartedUtc=[datetime]::UtcNow.ToString('o')}
 $bytes=[Text.Encoding]::UTF8.GetBytes((ConvertTo-Json $value -Compress))
 $stream=[IO.File]::Open($file,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
 try{$stream.Write($bytes,0,$bytes.Length);$stream.Flush($true)}finally{$stream.Dispose()}
}
function Test-ManagedJsonEquality($a,$b){(ConvertTo-Json -InputObject $a -Depth 100 -Compress) -ceq (ConvertTo-Json -InputObject $b -Depth 100 -Compress)}
function ComposeArgs($e,$files){$a=@('compose','-p',$e.Project,'--project-directory',$e.Directory);foreach($f in $files){$a+=@('-f',$f)};return $a}
$channels=@{'local-sonarr'='lscr.io/linuxserver/sonarr:latest';'local-radarr'='lscr.io/linuxserver/radarr:latest';'local-lidarr'='lscr.io/linuxserver/lidarr:latest';'local-prowlarr'='lscr.io/linuxserver/prowlarr:latest';'local-audiobookshelf'='ghcr.io/advplyr/audiobookshelf:latest'}
$sourceFiles=@{'local-uptime-kuma'=@('D:\Docker\Compose\uptime-kuma\Year-Badges\Dockerfile','D:\Docker\Compose\uptime-kuma\Year-Badges\patch-kuma.js');'local-whispersubs-chunk-proxy'=@('D:\Docker\Compose\whispersubs-worker\Dockerfile.chunk-proxy-py315');'local-whispersubs-gpu-worker'=@('D:\Docker\Compose\whispersubs-worker\worker\Dockerfile','D:\Docker\Compose\whispersubs-worker\worker\adapter.py','D:\Docker\Compose\whispersubs-worker\worker\entrypoint.sh')}
$safeTargets=@{
 'local-sonarr'=@{Path='D:\Docker\Volumes\sonarr';Mount='/config';Url='https://sonarr.lab.home.arpa';Codes=@('200','302','401','403')}
 'local-prowlarr'=@{Path='D:\Docker\Volumes\prowlarr';Mount='/config';Url='https://prowlarr.lab.home.arpa';Codes=@('200','302','401','403')}
 'qbittorrent'=@{Path='D:\Docker\Volumes\qbittorrent';Mount='/config';Url='https://qbittorrent.lab.home.arpa';Codes=@('200')}
 'open-webui'=@{Path='D:\Docker\Volumes\open-webui';Mount='/app/backend/data';Url='https://ai.lab.home.arpa/health';Codes=@('200')}
}
$breaker=Join-Path $root 'deployment-blocked.json'
function Test-ManagedHttp($target){
 $code= & curl.exe --ssl-revoke-best-effort --silent --show-error --max-time 10 --output NUL --write-out '%{http_code}' $target.Url
 if($LASTEXITCODE -ne 0 -or [string]$code -notin $target.Codes){throw "HTTP check failed: $($target.Url) ($code)"}
 Write-Host "HTTP PASS: $($target.Url) $code"
}
function Test-ManagedKumaServer {Test-ManagedHttp @{Url='http://127.0.0.1:4301';Codes=@('200','302')}}
function Invoke-ManagedArchive($image,$source,$dir,[switch]$Restore){
 $source=[IO.Path]::GetFullPath($source);$dir=[IO.Path]::GetFullPath($dir)
 if(-not (Test-Path -LiteralPath $source -PathType Container)){throw 'Missing data directory'}
 $exclude='';$clear='find /recovery-data -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +';
 if($source -eq $safeTargets['open-webui'].Path){$exclude='--exclude=./cache';$clear='find /recovery-data -mindepth 1 -maxdepth 1 ! -name cache -exec rm -rf -- {} +'}
 if($source -eq $safeTargets['qbittorrent'].Path){$exclude='--exclude=./qBittorrent/ipc-socket'}
 $archive=Join-Path $dir 'data.tar';$hashFile=Join-Path $dir 'data.sha256'
 $mount="type=bind,source=$source,target=/recovery-data"
 if(-not $Restore){$mount+=',readonly'}
 $argsList=@('run','--rm','--pull','never','--network','none','--user','0:0','--mount',$mount,'--mount',"type=bind,source=$dir,target=/recovery-out",'--entrypoint','/bin/sh',$image,'-c')
 if($Restore){
  if(-not (Test-Path $archive) -or -not (Test-Path $hashFile)){throw 'Recovery archive missing'}
  if((Get-FileHash $archive -Algorithm SHA256).Hash -ne (Get-Content $hashFile -Raw).Trim()){throw 'Recovery archive hash mismatch'}
  $null=Invoke-ManagedDocker ($argsList+@('set -eu; tar -tf /recovery-out/data.tar >/dev/null; '+$clear+'; tar -xf /recovery-out/data.tar -C /recovery-data'))
 }else{
  $null=Invoke-ManagedDocker ($argsList+@('set -eu; tar '+$exclude+' -cf /recovery-out/data.tar -C /recovery-data .; tar -tf /recovery-out/data.tar >/dev/null'))
  if(-not (Test-Path $archive)){throw 'Archive missing after backup'}
  (Get-FileHash $archive -Algorithm SHA256).Hash | Set-Content $hashFile -Encoding ascii
 }
}

$script:ManagedKumaMonitorColumns = $null
function Get-ManagedKumaRows([string]$name){
  $kp=Get-Content (Join-Path $root 'kuma-verification-policy.json') -Raw | ConvertFrom-Json -AsHashtable
  if(-not $kp.ContainsKey($name)){throw 'No Kuma mapping'}
  $ids=@($kp[$name].Monitors | ForEach-Object {[int]$_})
  if(-not $ids.Count -or @($ids | Sort-Object -Unique).Count -ne $ids.Count){throw 'Invalid or duplicate Kuma monitor mapping'}
  if($null -eq $script:ManagedKumaMonitorColumns){
   $schema=@(Get-ManagedDockerJson @('exec','local-uptime-kuma','sqlite3','-readonly','-json','/app/data/kuma.db','PRAGMA table_info(monitor);'))
   $script:ManagedKumaMonitorColumns=@($schema | ForEach-Object {[string]$_.name})
  }
  $tokenExpr='NULL'
  if($script:ManagedKumaMonitorColumns -contains 'pushToken'){$tokenExpr='m."pushToken"'}
  elseif($script:ManagedKumaMonitorColumns -contains 'push_token'){$tokenExpr='m."push_token"'}
  $sql="SELECT m.id,m.name,m.type,m.active,m.interval,$tokenExpr AS push_token,h.id AS heartbeat_id,h.status,ROUND((julianday('now')-julianday(h.time))*86400) AS age_seconds FROM monitor m LEFT JOIN heartbeat h ON h.id=(SELECT MAX(x.id) FROM heartbeat x WHERE x.monitor_id=m.id) WHERE m.id IN ($($ids -join ','));"
  $rows=@(Get-ManagedDockerJson @('exec','local-uptime-kuma','sqlite3','-readonly','-json','/app/data/kuma.db',$sql))
  if($rows.Count -ne $ids.Count){throw 'Missing Kuma monitor rows'}
  return $rows
}
# WUD_KUMA_PUSH_DISPATCH_V1
function Send-ManagedKumaPush([string]$name){
  $rows=@(Get-ManagedKumaRows $name)
  $pushRows=@($rows | Where-Object {[string]$_.type -ieq 'push'})
  foreach($r in $pushRows){
   if([int]$r.active -ne 1){throw "Mapped Push monitor is inactive: $name / $($r.id)"}
   $token=[string]$r.push_token
   if($token -notmatch '^[A-Za-z0-9_-]{16,128}$'){throw "Mapped Push monitor token unavailable: $name / $($r.id)"}
   $uri='http://127.0.0.1:4301/api/push/'+[uri]::EscapeDataString($token)+'?status=up&msg=OK&ping='
   try{
    $reply=Invoke-WebRequest -Uri $uri -Method Get -TimeoutSec 10 -MaximumRedirection 0 -SkipHttpErrorCheck -ErrorAction Stop
   }catch{
        $detail = [string]$_.Exception.InnerException.Message
    if (-not $detail) { $detail = [string]$_.Exception.Message }
    if ($token) { $detail = $detail.Replace($token, '[REDACTED]') }
    throw "Kuma Push request failed for $name monitor $($r.id): $($_.Exception.GetType().Name): $detail"
   }
   $acknowledged=$false
   if([int]$reply.StatusCode -eq 200){
    $bodyText=[string]$reply.Content
    if($bodyText -match '^\s*OK\s*$'){
     $acknowledged=$true
    }else{
     try{
      $ackObject=ConvertFrom-Json -InputObject $bodyText -AsHashtable -ErrorAction Stop
      $acknowledged=(
       $ackObject -is [System.Collections.IDictionary] -and
       $ackObject.Contains('ok') -and
       $ackObject['ok'] -is [bool] -and
       $ackObject['ok']
      )
     }catch{
      $acknowledged=$false
     }
    }
   }
   if(-not $acknowledged){
    throw "Kuma Push endpoint did not acknowledge UP for $name monitor $($r.id)"
   }
   # WUD_KUMA_PUSH_ACK_JSON_V2
   Write-Host "KUMA PUSH ACCEPTED: $name monitor $($r.id)"
  }
  if(-not $pushRows.Count){Write-Host "KUMA PUSH: no Push-type monitor mapped for $name"}
}function Test-ManagedKumaRows($rows,$baseline){
 foreach($r in $rows){
  if($r.active -ne 1 -or $r.status -ne 1 -or $null -eq $r.age_seconds -or $r.age_seconds -lt -5 -or $r.age_seconds -gt [math]::Max(180,([int]$r.interval+60))){return $false}
  if($baseline){$b=@($baseline | Where-Object id -eq $r.id);if($b.Count -ne 1 -or [long]$r.heartbeat_id -le [long]$b[0].heartbeat_id){return $false}}
 };return $true
}
# WUD_KUMA_INTERVAL_V2
function Wait-ManagedKuma([string]$name,$baseline){
    $kp = Get-Content (Join-Path $root 'kuma-verification-policy.json') -Raw |
        ConvertFrom-Json -AsHashtable

    $timeout = [int]$kp[$name].RecoveryTimeoutSeconds

    if ($timeout -lt 180 -or $timeout -gt 1800) {
        throw 'Invalid Kuma recovery timeout policy'
    }

    $deadline = [datetime]::UtcNow.AddSeconds($timeout)

    do {
        $rows = @(Get-ManagedKumaRows $name)

        if (Test-ManagedKumaRows $rows $baseline) {
            Write-Host "KUMA FRESH UP: $name"
            return
        }

        Start-Sleep -Seconds 5
    } while ([datetime]::UtcNow -lt $deadline)

    throw "Kuma fresh UP timeout: $name"
}
function Test-ManagedApplication([string]$name){
 Test-ManagedHttp $safeTargets[$name]
 if($name -in @('local-sonarr','local-prowlarr')){
  $t=$safeTargets[$name];[xml]$xml=Get-Content (Join-Path $t.Path 'config.xml') -Raw
  $key=[string]$xml.Config.ApiKey;if($key -notmatch '^[a-zA-Z0-9_-]+$'){throw 'Missing or unexpected API key format'}
  $route=if($name -eq 'local-sonarr'){'/api/v3/system/status'}else{'/api/v1/system/status'}
  $raw=@("header = `"X-Api-Key: $key`"") | & curl.exe --config - --ssl-revoke-best-effort --silent --show-error --fail --max-time 15 ($t.Url+$route)
  if($LASTEXITCODE -ne 0){throw "Authenticated API failed: $name"}
  $status=($raw -join "`n") | ConvertFrom-Json -AsHashtable
  if([string]$status.version -notmatch '^\d+\.\d+'){throw 'Invalid application version'}
  Write-Host "API PASS: $name $($status.version)"
 }elseif($name -eq 'qbittorrent'){
  $cred=Import-Clixml "$env:LOCALAPPDATA\Homelab\Credentials\qBittorrent.xml"
  $url='http://127.0.0.1:9432/api/v2'
  $login=Invoke-WebRequest -Uri "$url/auth/login" -Method Post -Body @{username=$cred.UserName;password=$cred.GetNetworkCredential().Password} -SessionVariable session -TimeoutSec 15
  if($login.StatusCode -notin @(200,204)){throw 'qBittorrent login failed'}
  $v=Invoke-RestMethod -Uri "$url/app/version" -WebSession $session -TimeoutSec 15
  $items=Invoke-RestMethod -Uri "$url/torrents/info" -WebSession $session -TimeoutSec 15
  if([string]$v -notmatch '^v?\d+\.\d+' -or $null -eq $items){throw 'Invalid qBittorrent API response'}
  Write-Host "API PASS: qBittorrent $v, $(@($items).Count) torrents"
 }
}
function Send-ManagedNotice([string]$type,[string]$message,[string]$eventId){
 $nr='D:\Docker\Maintenance\Notification-ServiceAPI'
 $cfg=Get-Content (Join-Path $nr 'bridge-settings.json') -Raw | ConvertFrom-Json -AsHashtable
 if(-not $cfg.secret -or [int]$cfg.port -ne 8719 -or -not $cfg.targets.watcher -or $cfg.targets.watcher -ne $cfg.targets.available -or $cfg.targets.watcher -ne $cfg.targets.rollback -or $cfg.targets.watcher -eq $cfg.targets.kuma){throw 'Dedicated WUD routing validation failed'}
 $test=($Action -ne 'Deploy' -or [string]$Container -like 'wud-fixture-*' -or $message -like 'ISOLATED TEST ONLY:*')
 $event=@{type=$type;message=$message;event_id=$eventId;container=$Container;old='';new='';image='';watcher='local';test=$test;mention_everyone=(-not $test)}
 if($Action -eq 'NotificationTest'){
  $c=Get-ManagedContainerInspect 'local-sonarr'
  $event.container='local-sonarr';$event.image=[string]$c.Config.Image
 }
 if($Action -eq 'Deploy'){
  if($record){$event.old=[string]$record.Previous;$event.new=[string]$record.Candidate;$event.image=[string]$record.ImageReference}
  if($type -eq 'failure' -and $message -match 'rollback failed'){$event.type='rollback_failed'}
 }
 $uri='http://127.0.0.1:8719/hook/'+[uri]::EscapeDataString([string]$cfg.secret)+'/watcher'
 try{$reply=Invoke-WebRequest -Uri $uri -Method Post -ContentType 'application/json' -Body (ConvertTo-Json @{managed_event=$event} -Depth 10 -Compress) -TimeoutSec 30 -MaximumRedirection 0 -SkipHttpErrorCheck -ErrorAction Stop}catch{throw ('Dedicated WUD bridge transport failed: '+$_.Exception.GetType().Name+'; no fallback attempted')}
 if($reply.StatusCode -ne 200){throw "Dedicated WUD bridge HTTP $($reply.StatusCode); no fallback attempted"}
 try{$ack=$reply.Content | ConvertFrom-Json -AsHashtable}catch{throw 'Invalid WUD bridge acknowledgment'}
 if($ack.accepted -ne $true -or [string]$ack.id -notmatch '^[a-f0-9]{64}$'){throw 'WUD bridge did not acknowledge event'}
 if($reply.StatusCode -notin @(200,201,202,204)){throw 'WUD bridge did not accept request'}
 Write-Host "WUD BRIDGE HTTP $($reply.StatusCode): $type | Event $($ack.id)"
 if($Action -eq 'NotificationTest'){
  $settings=Get-Content (Join-Path $nr 'service-settings.json') -Raw | ConvertFrom-Json -AsHashtable
  if(-not $settings.TOKEN){throw 'Missing ServiceAPI status authentication'}
  $deadline=(Get-Date).AddSeconds(40)
  do{
   $status=Invoke-RestMethod -Uri ('http://127.0.0.1:8718/v1/events/status?id='+$ack.id) -Headers @{Authorization=('Bearer '+$settings.TOKEN)} -TimeoutSec 5
   if($status.status -eq 'sent'){Write-Host 'PASS: ServiceAPI confirmed Discord delivery';return}
   if($status.status -eq 'failed'){throw 'ServiceAPI recorded notification delivery failure'}
   Start-Sleep -Seconds 2
  }while((Get-Date) -lt $deadline)
  Write-Warning 'Notification queued; Discord delivery not yet confirmed'
 }
}
function Test-ManagedMount([string]$name,$c){
 $t=$safeTargets[$name];$m=@($c.Mounts | Where-Object Destination -eq $t.Mount)
 if($m.Count -ne 1 -or $m[0].Type -ne 'bind' -or -not $m[0].RW -or [IO.Path]::GetFullPath($m[0].Source) -ne [IO.Path]::GetFullPath($t.Path)){throw 'Application mount mismatch'}
 $base=[IO.Path]::GetFullPath($t.Path)
 $stack=[Collections.Generic.Stack[string]]::new();$stack.Push($base)
 if((Get-Item -LiteralPath $base -Force).Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'Application root is a reparse point'}
 while($stack.Count){
  $parent=$stack.Pop()
  foreach($item in Get-ChildItem -LiteralPath $parent -Force -ErrorAction Stop){
   $rel=[IO.Path]::GetRelativePath($base,$item.FullName)
   if($name -eq 'open-webui' -and $rel -eq 'cache'){
    if(-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)){throw 'Cache root is not an ordinary directory'}
    continue
   }
   if($name -eq 'qbittorrent' -and $rel -eq 'qBittorrent\ipc-socket' -and -not $item.PSIsContainer){
    if($c.State.Running){$kind=Invoke-ManagedDocker @('exec',$name,'stat','-c','%F','/config/qBittorrent/ipc-socket');if($kind.Trim() -ne 'socket'){throw 'IPC object is not a socket'}}
    continue
   }
   if($item.Attributes -band [IO.FileAttributes]::ReparsePoint){throw "Unexpected reparse point: $rel"}
   if($item.PSIsContainer){$stack.Push($item.FullName)}
  }
 }
 Write-Host "MOUNT PASS: $name (scoped runtime exclusions)"
}

$lock=[IO.File]::Open((Join-Path $root 'managed-update.lock'),'OpenOrCreate','ReadWrite','None')
try {
 $policy=@(Get-Content (Join-Path $root 'update-policy.json') -Raw | ConvertFrom-Json -AsHashtable)
 $map=@(Get-Content $mapPath -Raw | ConvertFrom-Json -AsHashtable)
 if($Action -eq 'Install'){
  $dest=Join-Path $root 'Invoke-WUDManagedUpdates.ps1'
  if($PSCommandPath -ne $dest){if(Test-Path $dest){Copy-Item $dest "$dest.bak-$(Get-Date -Format yyyyMMdd-HHmmss)"};Copy-Item $PSCommandPath $dest -Force}
  $bp=Join-Path $root 'source-observation.json'
  if(-not (Test-Path $bp)){
   $h=@{};foreach($n in $sourceFiles.Keys){foreach($f in $sourceFiles[$n]){if(Test-Path -LiteralPath $f){$h[$f]=(Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash}}};WriteJson $h $bp
  }
  Write-Host "INSTALLED: $dest (no scheduled deployment enabled)";return
 }
 if($Action -eq 'Scan'){
  $cache=@{};$base=@(Get-Content (Join-Path $root 'upstream-baselines.json') -Raw | ConvertFrom-Json -AsHashtable)
  $bp=Join-Path $root 'source-observation.json';$observed=@{};if(Test-Path $bp){$observed=Get-Content $bp -Raw | ConvertFrom-Json -AsHashtable}
  $rows=foreach($p in $policy){
   $n=$p.Container;$failure=$null;$status='Unresolved';$remote=$null;$source=$p.Source;$health='Unknown'
   try{
    $liveName=if($n -ceq 'nginx-proxy-manager' -and $p.Project -ceq 'local-proxy'){'local-nginx-proxy-manager'}else{$n}
    $c=Get-ManagedContainerInspect $liveName;$health=$c.State.Health.Status
    if($sourceFiles.ContainsKey($n)){
     $changed=@($sourceFiles[$n] | Where-Object { (Test-Path -LiteralPath $_) -and $observed.Contains($_) -and (Get-FileHash -LiteralPath $_ -Algorithm SHA256).Hash -ne $observed[$_] })
     $missing=@($sourceFiles[$n] | Where-Object { -not (Test-Path -LiteralPath $_) -or -not $observed.Contains($_) })
     $status=if($missing.Count){'SourceInputsUnresolved'}elseif($changed.Count){'ObservedSourceChanged'}else{'ObservedSourceUnchanged_BuildProvenanceUnverified'}
    }elseif($p.Mode -eq 'LocalSource'){$watcherFiles=@('D:\Docker\Compose\wud\event-watcher\watcher.rich.py','D:\Docker\Compose\wud\event-watcher\scan_heartbeat.py');$watcherBaseline=Join-Path $root 'watcher-source-observation.json';$current=@{};foreach($f in $watcherFiles){if(-not (Test-Path -LiteralPath $f -PathType Leaf)){throw 'Watcher source missing'};$current[$f]=(Get-FileHash -LiteralPath $f).Hash};if(-not (Test-Path $watcherBaseline)){$status='SourceBaselineRequired'}else{$prior=Get-Content $watcherBaseline -Raw | ConvertFrom-Json -AsHashtable;$different=@($watcherFiles | Where-Object {$prior[$_] -ne $current[$_]});$status=if($different.Count){'ObservedSourceChanged'}else{'ObservedSourceUnchanged_BuildProvenanceUnverified'}}}else{
     $im=Get-ManagedImageInspect $c.Image
     if($channels.ContainsKey($n)){$source=$channels[$n]}
     if($p.Mode -eq 'CustomUpstream'){$key=if($n -eq 'private-coredns'){'coredns'}else{'rustdesk'};$b=@($base | Where-Object Name -eq $key)[0];$source=$b.Upstream;$im=Get-ManagedImageInspect $b.BaseId}
     if(-not $cache.ContainsKey($source)){
      try{$raw=Invoke-ManagedDocker @('buildx','imagetools','inspect',$source);$m=[regex]::Match($raw,'(?m)^Digest:\s+(sha256:[a-f0-9]{64})');if(-not $m.Success){throw 'No digest'};$cache[$source]=$m.Groups[1].Value}catch{$cache[$source]=$null;Write-Warning ("Registry check failed for {0}: {1}" -f $source,$_.Exception.Message)};Start-Sleep -Milliseconds 500
     }
     $remote=$cache[$source];$known=@($im.RepoDigests | ForEach-Object {($_ -split '@')[-1]})
     $status=if(-not $remote){'RegistryCheckFailed'}elseif($remote -in $known){'UpstreamUnchanged'}elseif(-not $known.Count){'LocalDigestUnavailable'}else{'DigestChangedReview'}
    }
   }catch{$status='CheckFailed';$failure=$_.Exception.Message;Write-Warning ("Check failed for {0}: {1}" -f $n,$failure)}
   [pscustomobject]@{Container=$n;Health=$health;Mode=$p.Mode;Source=$source;Status=$status;RemoteDigest=$remote;Error=$failure}
  }
  WriteJson @($rows) (Join-Path $root 'registry-status.json');$rows | Format-Table Container,Health,Status -AutoSize;return
 }
 if($Action -eq 'NotificationTest'){Send-ManagedNotice 'info' 'Managed update routing test. No production change.' ('wud-routing-'+[guid]::NewGuid());return}
 if($Action -eq 'IntegrationTest'){
  foreach($n in $safeTargets.Keys){
   Test-ManagedMount $n (Get-ManagedContainerInspect $n)
   Test-ManagedApplication $n
   $rows=@(Get-ManagedKumaRows $n)
   if(-not (Test-ManagedKumaRows $rows $null)){throw "Kuma baseline failed: $n"}
   if(Test-ManagedKumaRows $rows $rows){throw 'Stale heartbeat incorrectly accepted'}
   $next=@($rows | ForEach-Object { $x=@{};foreach($k in $_.Keys){$x[$k]=$_[$k]};$x.heartbeat_id=[long]$x.heartbeat_id+1;$x })
   if(-not (Test-ManagedKumaRows $next $rows)){throw 'Fresh heartbeat fixture failed'}
   $next[0].status=0
   if(Test-ManagedKumaRows $next $rows){throw 'DOWN heartbeat incorrectly accepted'}
   Write-Host "PASS: $n Kuma fresh/stale/DOWN fixture"
  }
  Write-Host 'Notification test is separate: -Action NotificationTest'
  Write-Host 'INTEGRATION PASS. Production deployment remains blocked.';return
 }
 # WUD_KUMA_LIVE_PUSH_TEST_V1
 if($Action -eq 'PushVerificationTest'){
  if(Test-Path $breaker){throw 'Persistent deployment circuit breaker active; refusing live Push verification'}
  foreach($n in @('open-webui','qbittorrent','local-prowlarr','local-sonarr')){
   $baseline=@(Get-ManagedKumaRows $n)
   if(-not (Test-ManagedKumaRows $baseline $null)){throw "Kuma baseline is not currently healthy: $n"}
   $pushRows=@($baseline | Where-Object {[string]$_.type -ieq 'push'})
   if($pushRows.Count -ne 1){throw "Expected exactly one mapped Push monitor for $n; found $($pushRows.Count)"}
   Send-ManagedKumaPush $n
   Wait-ManagedKuma $n $baseline
   Write-Host "LIVE PUSH VERIFICATION PASS: $n"
  }
  Write-Host 'LIVE PUSH VERIFICATION PASS: all four mapped services. No Docker deployment performed.'
  return
 }
 if($Action -eq 'SafetyTest'){
  Test-ManagedKumaServer
  foreach($n in $safeTargets.Keys){
   $t=$safeTargets[$n];$c=Get-ManagedContainerInspect $n
   $m=@($c.Mounts | Where-Object Destination -eq $t.Mount)
   if($m.Count -ne 1 -or $m[0].Type -ne 'bind' -or [IO.Path]::GetFullPath($m[0].Source) -ne [IO.Path]::GetFullPath($t.Path)){throw "Mount mismatch: $n"}
   Test-ManagedHttp $t
  }
  $test=Join-Path $root ('safety-test-'+(Get-Date -Format yyyyMMdd-HHmmss-fff));$data=Join-Path $test 'fixture';$out=Join-Path $test 'archive'
  New-Item -ItemType Directory -Path $data,$out -Force | Out-Null
  'original fixture' | Set-Content (Join-Path $data 'original.txt')
  $im=(Get-ManagedContainerInspect 'local-sonarr').Image
  Invoke-ManagedArchive $im $data $out
  'changed fixture' | Set-Content (Join-Path $data 'original.txt')
  'candidate extra' | Set-Content (Join-Path $data 'extra.txt')
  Invoke-ManagedArchive $im $data $out -Restore
  if((Get-Content (Join-Path $data 'original.txt') -Raw).Trim() -ne 'original fixture' -or (Test-Path (Join-Path $data 'extra.txt'))){throw 'Fixture recovery failed'}
  Write-Host "SAFETY FIXTURE PASS: $test"
  Write-Host 'Production untouched. Kuma individual monitor verification still pending.'
  return
 }
 if(-not $Container){throw 'Specify -Container'}
 $p=@($policy | Where-Object Container -eq $Container);if($p.Count -ne 1){throw 'Unknown container'};$p=$p[0]
 if($Action -eq 'CustomPreflight'){
  if($p.Mode -ne 'CustomUpstream' -or -not $CandidateImage){throw 'Only validated custom upstream candidates supported; specify -CandidateImage'}
  & pwsh -NoProfile -File (Join-Path $root 'Invoke-WUDCustomUpdate.ps1') -Action Preflight -Project $p.Project -Service $p.Service -CandidateImage $CandidateImage
  if($LASTEXITCODE -ne 0){throw 'Custom preflight failed'};return
 }
 # Keep stateful databases, AIO, WUD self-update and custom builds out of generic deployer.
 if($p.Mode -notin @('ManualRegistry','AutomaticRequestedNotEnabled') -or $Container -in @('wud','databases-redis-1','databases-postgres-1','photoprism-mariadb')){throw 'Dedicated update workflow required'}
 $old=Get-ManagedContainerInspect $Container
 if($old.State.Health.Status -ne 'healthy'){throw 'Current service unhealthy'}
 $e=@($map | Where-Object Project -eq $p.Project);if($e.Count -ne 1){throw 'Project missing or ambiguous'};$e=$e[0];$s=$p.Service
 if($old.Config.Labels['com.docker.compose.project'] -ne $e.Project -or $old.Config.Labels['com.docker.compose.service'] -ne $s){throw 'Compose ownership mismatch'}
 $a=ComposeArgs $e $e.Files
 $before=Get-ManagedDockerJson ($a+@('config','--format','json'))
 $svc=$before.services[$s]
 if($svc.container_name -ne $Container -or $svc.image -ne $old.Config.Image){throw 'Canonical deployment differs from running service'}
 $source=if($channels.ContainsKey($Container)){$channels[$Container]}else{$p.Source}
 $repo=$source -replace ':[^/:]+$',''
 if($CandidateImage -notmatch ('^'+[regex]::Escape($repo)+'@sha256:[a-f0-9]{64}$')){throw "Use an explicitly reviewed immutable candidate: $repo@sha256:<digest>"}
 $new=Get-ManagedImageInspect $CandidateImage
 if($new.Id -eq $old.Image){Write-Host 'UNCHANGED: candidate already running';return}
 $oldImage=Get-ManagedImageInspect $old.Image
 if($new.Os -ne $oldImage.Os -or $new.Architecture -ne $oldImage.Architecture){throw 'Candidate platform differs'}
 if(-not $svc.healthcheck){throw 'Explicit Compose healthcheck required'}
 Write-Host "PREFLIGHT PASS: $Container $($old.Image) -> $($new.Id)"
 if($Action -eq 'Preflight'){return}
 if(-not $ConfirmDeploy){throw 'Explicit -ConfirmDeploy required after backup and migration review'}
 if(Test-Path $breaker){throw 'Persistent deployment circuit breaker active'}
 # No approval file is created by this installer. A missing, expired, or malformed approval blocks deployment.
 $approvalPath=Join-Path $root 'production-deployment-approved.json'
 if(-not (Test-Path -LiteralPath $approvalPath -PathType Leaf)){throw 'Production deployment blocked: no reviewed authorization'}
 $approvalText=Get-Content -LiteralPath $approvalPath -Raw
 $approvalHash=Get-ManagedRetryKey $approvalText
 $approval=$approvalText | ConvertFrom-Json -AsHashtable -DateKind String
 if($approval.Enabled -isnot [bool] -or -not $approval.Enabled -or $approval.Schema -ne 1){throw 'Production authorization disabled or invalid'}
 $expiry=[datetimeoffset]::Parse([string]$approval.ExpiresUtc,[Globalization.CultureInfo]::InvariantCulture)
 if($expiry -le [datetimeoffset]::UtcNow){throw 'Production authorization expired'}
 $matches=@($approval.ManualCandidates | Where-Object {$_.Container -ceq $Container -and $_.CandidateImage -ceq $CandidateImage})
 $automatic=($Container -ceq 'open-webui' -and $p.Mode -eq 'AutomaticRequestedNotEnabled' -and $approval.AutomaticOpenWebUI -is [bool] -and $approval.AutomaticOpenWebUI)
 if($matches.Count -ne 1 -and -not $automatic){throw 'Candidate is not authorized'}
 if(-not $safeTargets.ContainsKey($Container)){throw 'No approved application data recovery mapping'}
 Assert-ManagedRetryAllowed $Container $new.Id $approvalHash ([bool]$automatic)
 Test-ManagedMount $Container $old
 Test-ManagedApplication $Container
 $baseline=@(Get-ManagedKumaRows $Container)
 if(-not (Test-ManagedKumaRows $baseline $null)){throw 'Kuma baseline failed'}

 $stamp=Get-Date -Format 'yyyyMMdd-HHmmss-fff';$dir=Join-Path $root "managed-receipts\$Container-$stamp";New-Item -ItemType Directory -Path $dir -Force | Out-Null
 $tag="local/update-recovery:${Container}-$stamp";$null=Invoke-ManagedDocker @('image','tag',$old.Image,$tag)
 $record=@{Container=$Container;Previous=$old.Image;Candidate=$new.Id;ImageReference=[string]$old.Config.Image;RecoveryTag=$tag;Status='Prepared'};WriteJson $record (Join-Path $dir 'receipt.json')
 Copy-Item $mapPath (Join-Path $dir 'deployment-map.before.json')
 function MakeOverlay($file,$image){$o=@{services=@{}};$o.services[$s]=@{image=$image};WriteJson $o $file}
 function Verify($expected){
  for($i=0;$i -lt 80;$i++){
   Start-Sleep -Seconds 3;$c=Get-ManagedContainerInspect $Container
   if($c.Image -ne $expected){throw 'Unexpected running image'}
   if($c.State.Health.Status -ne 'healthy'){continue}
   $m1=@($old.Mounts | ForEach-Object {"$($_.Type)|$($_.Source)|$($_.Destination)|$($_.RW)"} | Sort-Object);$m2=@($c.Mounts | ForEach-Object {"$($_.Type)|$($_.Source)|$($_.Destination)|$($_.RW)"} | Sort-Object)
   if(-not (Test-ManagedJsonEquality $m1 $m2) -or -not (Test-ManagedJsonEquality $old.Config.Healthcheck $c.Config.Healthcheck)){throw 'Mount or healthcheck drift'}
   foreach($n in $old.NetworkSettings.Networks.Keys){if(-not $c.NetworkSettings.Networks.Contains($n)){throw 'Network missing'};foreach($alias in $old.NetworkSettings.Networks[$n].Aliases){if($alias -and $alias -notin $c.NetworkSettings.Networks[$n].Aliases){throw 'Alias missing'}}};return
  };throw 'Health timeout'
 }
 $originalFiles=@($e.Files);$overlay=Join-Path $dir 'candidate.json';MakeOverlay $overlay $CandidateImage
 $b=ComposeArgs $e ($originalFiles+@($overlay));$after=Get-ManagedDockerJson ($b+@('config','--format','json'));$before.services[$s].image=$CandidateImage
 if(-not (Test-ManagedJsonEquality $before $after)){throw 'Compose parity failed'}
 if((Get-ManagedContainerInspect $Container).Id -ne $old.Id){throw 'Container changed during preflight'}
 $data=$safeTargets[$Container].Path
 $backupComplete=$false;$candidateAttempted=$false
 # Persistent blocker survives abrupt process termination. Never clear it on an unverified recovery.
 # Reserve before any service mutation. A crash between reservation and breaker creation also blocks future deploys.
 Reserve-ManagedAttempt $Container $CandidateImage $new.Id $approvalHash (Join-Path $dir 'receipt.json')
 WriteJson @{Container=$Container;Receipt=$dir;Status='TransactionInProgress';At=[datetime]::UtcNow.ToString('o')} $breaker
 try{
  $record.Status='BackingUp';WriteJson $record (Join-Path $dir 'receipt.json')
  $null=Invoke-ManagedDocker @('stop','--time','60',$Container)
  Test-ManagedMount $Container (Get-ManagedContainerInspect $Container)
  Invoke-ManagedArchive $tag $data $dir
  $backupComplete=$true;$record.Status='BackupVerified';WriteJson $record (Join-Path $dir 'receipt.json')
  $candidateBaseline=@(Get-ManagedKumaRows $Container)
  $candidatePolicy=Get-Content (Join-Path $root 'kuma-verification-policy.json') -Raw | ConvertFrom-Json -AsHashtable
  $candidateExpectedIds=@($candidatePolicy[$Container].Monitors)
  if($candidateBaseline.Count -ne $candidateExpectedIds.Count){throw 'Candidate Kuma baseline incomplete'}
  $candidateAttempted=$true;$record.Status='Deploying';WriteJson $record (Join-Path $dir 'receipt.json')
  $null=Invoke-ManagedDocker ($b+@('up','-d','--no-deps','--no-build','--pull','never','--force-recreate',$s))
  Verify $new.Id;Test-ManagedApplication $Container
  Send-ManagedKumaPush $Container;Wait-ManagedKuma $Container $candidateBaseline
  $e.Files=$originalFiles+@($overlay);WriteJson $map $mapPath;$record.Status='Healthy';WriteJson $record (Join-Path $dir 'receipt.json')
  Remove-Item -LiteralPath $breaker -ErrorAction Stop
 }catch{
  # WUD_CORE_CONTINUATION_V1
  $reason=$_.Exception.Message;$record.DeploymentError=$reason
  if($reason -like 'WUD_MUTATION_TIMEOUT:*'){
   $record.Status='InterruptedOperationUncertain';WriteJson $record (Join-Path $dir 'receipt.json')
   try{Send-ManagedNotice 'failure' "$Container operation timed out; further deployments blocked pending reconciliation." "$stamp-$Container-timeout"}catch{$record.NotificationError=$_.Exception.Message;WriteJson $record (Join-Path $dir 'receipt.json')}
   throw 'Docker operation timed out. Persistent circuit breaker remains active; automatic rollback withheld because daemon state is uncertain.'
  }
  $record.Status='RollbackAttempt';WriteJson $record (Join-Path $dir 'receipt.json')
  $restorationVerified=$false
  try{
   if($candidateAttempted){
    if(-not $backupComplete){throw 'No verified data backup'}
    $existing=@((Invoke-ManagedDocker @('ps','-a','--format','{{.Names}}')) -split "`n" | ForEach-Object {$_.Trim()})
    if($Container -in $existing){
     $null=Invoke-ManagedDocker @('stop','--time','60',$Container)
     Test-ManagedMount $Container (Get-ManagedContainerInspect $Container)
    }else{
     # Compose can fail after removing the original. Validate the recorded mount tree before restoring.
     $old.State.Running=$false;Test-ManagedMount $Container $old
    }
    Invoke-ManagedArchive $tag $data $dir -Restore
    $r=Join-Path $dir 'rollback.json';MakeOverlay $r $tag;$ra=ComposeArgs $e ($originalFiles+@($r))
    $null=Invoke-ManagedDocker ($ra+@('up','-d','--no-deps','--no-build','--pull','never','--force-recreate',$s))
    $e.Files=$originalFiles+@($r)
   }else{$null=Invoke-ManagedDocker @('start',$Container);$e.Files=$originalFiles}
   Verify $old.Image;Test-ManagedApplication $Container
   $restorationVerified=$true
   # Commit the restored image mapping even if monitoring is unavailable.
   WriteJson $map $mapPath
   $record.Status='RollbackApplicationRestored';WriteJson $record (Join-Path $dir 'receipt.json')
   $rollbackBaseline=@(Get-ManagedKumaRows $Container);Send-ManagedKumaPush $Container;Wait-ManagedKuma $Container $rollbackBaseline
   $record.Status='RollbackHealthy';WriteJson $record (Join-Path $dir 'receipt.json');Remove-Item -LiteralPath $breaker -ErrorAction Stop
  }catch{
   $record.RecoveryError=$_.Exception.Message
   if($restorationVerified){
    $record.Status='RollbackRestoredVerificationIncomplete'
    WriteJson $record (Join-Path $dir 'receipt.json')
    try{Send-ManagedNotice 'failure' "$Container restored; recovery verification incomplete. Further deployments blocked." "$stamp-$Container-verification"}catch{$record.NotificationError=$_.Exception.Message}
    throw 'Application restored; final recovery verification incomplete. Persistent circuit breaker remains active.'
   }
   $record.Status='RollbackFailed';WriteJson $record (Join-Path $dir 'receipt.json')
   try{Send-ManagedNotice 'failure' "$Container rollback failed. Further deployments blocked. Inspect local receipt." "$stamp-$Container-critical"}catch{$record.NotificationError=$_.Exception.Message}
   throw 'Rollback failed. Persistent circuit breaker remains active.'
  }
  try{Send-ManagedNotice 'recovery' "$Container update failed; old image, data and Kuma UP verified." "$stamp-$Container-recovery"}catch{Write-Warning 'Recovery notification not confirmed'}
  throw "Deployment failed: $reason. Recovery verified."
 }finally{WriteJson $record (Join-Path $dir 'receipt.json');Write-Host "Receipt: $dir"}
 try{Send-ManagedNotice 'success' "$Container deployment verified, Kuma UP." "$stamp-$Container-success"}catch{Write-Warning 'Success notification not confirmed'}
 Write-Host 'DEPLOY PASS'

}finally{$lock.Dispose()}
