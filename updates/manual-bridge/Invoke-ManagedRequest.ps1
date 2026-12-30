#requires -Version 7.5
[CmdletBinding()]
param([Parameter(Mandatory)][string]$BridgeRoot,[switch]$SelfTest)
$ErrorActionPreference='Stop'
$root='D:\Docker\Maintenance\WUD-Custom-Updates'
$repos=@{'local-sonarr'='lscr.io/linuxserver/sonarr';'local-prowlarr'='lscr.io/linuxserver/prowlarr';'qbittorrent'='lscr.io/linuxserver/qbittorrent'}
function Test-ApprovedPlatformDigest([string]$approvedDigest,[string]$requestedDigest,$index){
 if($approvedDigest -cnotmatch '^sha256:[a-f0-9]{64}$' -or $requestedDigest -cnotmatch '^sha256:[a-f0-9]{64}$'){return $false}
 if($approvedDigest -ceq $requestedDigest){return $true}
 if($index.mediaType -cnotin @('application/vnd.oci.image.index.v1+json','application/vnd.docker.distribution.manifest.list.v2+json')){return $false}
 $amd=@($index.manifests | Where-Object {$_.platform.os -ceq 'linux' -and $_.platform.architecture -ceq 'amd64' -and $_.mediaType -cin @('application/vnd.oci.image.manifest.v1+json','application/vnd.docker.distribution.manifest.v2+json')})
 return ($amd.Count -eq 1 -and $amd[0].digest -ceq $requestedDigest)
}
function Read-Registry([string]$Reference,[switch]$Raw){
 for($attempt=1;$attempt -le 2;$attempt++){
  $si=[Diagnostics.ProcessStartInfo]::new((Get-Command docker.exe -CommandType Application | Select-Object -First 1).Source)
  $si.UseShellExecute=$false
  $si.CreateNoWindow=$true
  $si.RedirectStandardOutput=$true
  $si.RedirectStandardError=$true
  foreach($a in @('--context','desktop-linux','buildx','imagetools','inspect',$Reference)){$si.ArgumentList.Add($a)}
  if($Raw){$si.ArgumentList.Add('--raw')}
  $p=[Diagnostics.Process]::new()
  $p.StartInfo=$si
  try{
   if(!$p.Start()){throw 'Registry process start failed'}
   $o=$p.StandardOutput.ReadToEndAsync()
   $e=$p.StandardError.ReadToEndAsync()
   if(!$p.WaitForExit(15000)){try{$p.Kill($true)}catch{};throw 'Registry process timeout'}
   if(![Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($o,$e),3000)){throw 'Registry output timeout'}
   if($p.ExitCode -eq 0 -and ![string]::IsNullOrWhiteSpace($o.Result)){return ($o.Result -split '\r?\n')}
  }finally{$p.Dispose()}
  if($attempt -lt 2){Start-Sleep -Milliseconds 750}
 }
 throw 'Registry resolution failed for approved reference'
}
function Read-UtcTimestamp($value){
 if($value -isnot [string] -or $value -cnotmatch '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,7})?(?:Z|[+-]\d{2}:\d{2})$'){throw 'Invalid timestamp format'}
 return [datetimeoffset]::Parse($value,[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::None)
}
function Read-Request($envelope,[byte[]]$key,[string]$id){
 if($envelope.payload -isnot [string] -or $envelope.mac -cnotmatch '^[a-f0-9]{64}$' -or $envelope.payload.Length -gt 4096){throw 'Malformed envelope'}
 $actual=[Security.Cryptography.HMACSHA256]::HashData($key,[Text.Encoding]::UTF8.GetBytes($envelope.payload))
 if(![Security.Cryptography.CryptographicOperations]::FixedTimeEquals($actual,[Convert]::FromHexString($envelope.mac))){throw 'Request signature invalid'}
 $r=$envelope.payload | ConvertFrom-Json -AsHashtable -DateKind String
 if($r.schema -ne 1 -or $r.id -cne $id -or $id -cnotmatch '^[a-f0-9]{32}$' -or $r.container -cnotin @($repos.Keys) -or $r.containerId -cnotmatch '^[a-f0-9]{64}$'){throw 'Invalid request identity'}
 $age=([datetimeoffset]::UtcNow-(Read-UtcTimestamp $r.created)).TotalSeconds
 if($age -lt -10 -or $age -gt 120){throw 'Request expired or future dated'}
 if($r.kind -ceq 'digest'){if($r.remote -cnotmatch '^sha256:[a-f0-9]{64}$'){throw 'Invalid digest'}}elseif($r.kind -ceq 'tag'){if($r.remote -cnotmatch '^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$'){throw 'Invalid tag'}}else{throw 'Unsupported update kind'}
 return $r
}
if($SelfTest){
 $ad='sha256:'+('a'*64)
 $child='sha256:'+('b'*64)
 $wrong='sha256:'+('c'*64)
 $fixture=@{mediaType='application/vnd.oci.image.index.v1+json';manifests=@(@{digest=$child;mediaType='application/vnd.oci.image.manifest.v1+json';platform=@{os='linux';architecture='amd64'}},@{digest=$wrong;mediaType='application/vnd.oci.image.manifest.v1+json';platform=@{os='linux';architecture='arm64'}})}
 if(!(Test-ApprovedPlatformDigest $ad $child $fixture)){throw 'Valid AMD64 mapping rejected'}
 if(!(Test-ApprovedPlatformDigest $ad $ad $null)){throw 'Exact digest rejected'}
 if(Test-ApprovedPlatformDigest $ad $wrong $fixture){throw 'Wrong platform accepted'}
 if(Test-ApprovedPlatformDigest $ad 'sha256:bad' $fixture){throw 'Malformed digest accepted'}
 $fixture.manifests+=@($fixture.manifests[0])
 if(Test-ApprovedPlatformDigest $ad $child $fixture){throw 'Ambiguous AMD64 mapping accepted'}
 Write-Host 'PASS: Approved platform mapping fixtures'
 $key=[Security.Cryptography.RandomNumberGenerator]::GetBytes(32);$id='a'*32
 $r=@{schema=1;id=$id;created=[datetimeoffset]::UtcNow.ToString('o');container='local-sonarr';containerId=('b'*64);kind='tag';remote='4.0.20.3014-ls6'}
 function Sign($r){$p=$r|ConvertTo-Json -Compress;@{payload=$p;mac=[Convert]::ToHexString([Security.Cryptography.HMACSHA256]::HashData($key,[Text.Encoding]::UTF8.GetBytes($p))).ToLowerInvariant()}}
 function Reject($e){$rejected=$false;try{$null=Read-Request $e $key $id}catch{$rejected=$true};if(!$rejected){throw 'Invalid fixture accepted'}}
 $culture=[Threading.Thread]::CurrentThread.CurrentCulture
 try{
  foreach($name in @('en-US','en-GB','ar-JO')){
   [Threading.Thread]::CurrentThread.CurrentCulture=[Globalization.CultureInfo]::GetCultureInfo($name)
   $r.container='local-sonarr';$r.remote='4.0.20.3014-ls6'
   $r.created=[datetimeoffset]::UtcNow.ToString('o',[Globalization.CultureInfo]::InvariantCulture)
   $null=Read-Request (Sign $r) $key $id
   $r.created=[datetime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'",[Globalization.CultureInfo]::InvariantCulture)
   $null=Read-Request (Sign $r) $key $id
   $bad=Sign $r;$bad.mac='0'*64;Reject $bad
   $r.container='other';Reject (Sign $r);$r.container='local-sonarr'
   $r.created=[datetimeoffset]::UtcNow.AddMinutes(-3).ToString('o',[Globalization.CultureInfo]::InvariantCulture);Reject (Sign $r)
   $r.created=[datetimeoffset]::UtcNow.AddMinutes(3).ToString('o',[Globalization.CultureInfo]::InvariantCulture);Reject (Sign $r)
   $r.created='2026-11-25T22:08:17';Reject (Sign $r)
   $r.created='invalid';Reject (Sign $r)
   $r.created=[datetimeoffset]::UtcNow.ToString('o',[Globalization.CultureInfo]::InvariantCulture)
   $r.remote='bad/tag';Reject (Sign $r)
   $r.kind='digest';$r.remote='sha256:'+('c'*64);$null=Read-Request (Sign $r) $key $id
   $r.remote='sha256:bad';Reject (Sign $r);$r.kind='tag'
   $expiry=[datetimeoffset]::UtcNow.AddMinutes(5).ToString('o',[Globalization.CultureInfo]::InvariantCulture)
   $approval=@{ExpiresUtc=$expiry}|ConvertTo-Json -Compress|ConvertFrom-Json -AsHashtable -DateKind String
   if((Read-UtcTimestamp $approval.ExpiresUtc) -le [datetimeoffset]::UtcNow){throw 'Approval timestamp regression'}
   Write-Host "PASS: $name request and approval timestamps, signature, allowlist, expiration, future date, tag and digest validation"
  }
 }finally{[Threading.Thread]::CurrentThread.CurrentCulture=$culture}
 return
}
# Disabled bridge still returns an explicit rejection to a signed request.
# The automatic runner holds this lock during deployment. An empty queue needs no lock.
if (!(Get-ChildItem -LiteralPath (Join-Path $BridgeRoot 'requests') -File -Filter '*.json' | Select-Object -First 1)) { return }
$lock=[IO.File]::Open((Join-Path $BridgeRoot 'worker.lock'),'OpenOrCreate','ReadWrite','None')
try{
 $key=[Convert]::FromHexString((Get-Content -LiteralPath (Join-Path $BridgeRoot 'key\secret') -Raw).Trim());if($key.Length -ne 32){throw 'Invalid key length'}
 foreach($f in @(Get-ChildItem -LiteralPath (Join-Path $BridgeRoot 'requests') -File -Filter '*.json' | Sort-Object CreationTimeUtc | Select-Object -First 1)){
  $id=$f.BaseName;if($id -cnotmatch '^[a-f0-9]{32}$' -or $f.Length -gt 8192 -or ($f.Attributes -band [IO.FileAttributes]::ReparsePoint)){throw 'Unexpected request file'}
  $claim=Join-Path $BridgeRoot "claims\$id.json";$response=Join-Path $BridgeRoot "responses\$id.json"
  # CreateNew is persistent replay protection. An interrupted claim requires manual reconciliation.
  if(Test-Path -LiteralPath $claim){
   if((Test-Path -LiteralPath (Join-Path $BridgeRoot "processed\$id.json") -PathType Leaf) -and (Test-Path -LiteralPath $response -PathType Leaf)){
    Move-Item -LiteralPath $f.FullName -Destination (Join-Path $BridgeRoot ('quarantine\'+$id+'-'+[guid]::NewGuid().ToString('N')+'.json'))
    Write-Warning 'Completed request replay quarantined; original result preserved';continue
   }
   throw 'Existing unresolved request claim; reconcile before continuing'
  }
  $s=[IO.File]::Open($claim,'CreateNew','Write','None');try{$b=[Text.Encoding]::UTF8.GetBytes('{"status":"Claimed"}');$s.Write($b);$s.Flush($true)}finally{$s.Dispose()}
  $status='Rejected';$detail='Request rejected';$started=$false;$stage='SignedRequest'
  try{
   $r=Read-Request (Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json -AsHashtable) $key $id
   $stage='Authorization'
   if(!(Test-Path -LiteralPath (Join-Path $BridgeRoot 'enabled.json') -PathType Leaf)){throw 'Bridge disabled'}
   $enable=Get-Content -LiteralPath (Join-Path $BridgeRoot 'enabled.json') -Raw | ConvertFrom-Json -AsHashtable
   if($enable.Schema -ne 1 -or $enable.Enabled -isnot [bool] -or !$enable.Enabled){throw 'Bridge disabled'}
   if(Test-Path -LiteralPath "$root\deployment-blocked.json"){throw 'Persistent breaker active'}
   $approval=Get-Content -LiteralPath "$root\production-deployment-approved.json" -Raw | ConvertFrom-Json -AsHashtable -DateKind String
   if($approval.Schema -ne 1 -or $approval.Enabled -isnot [bool] -or !$approval.Enabled -or (Read-UtcTimestamp $approval.ExpiresUtc) -le [datetimeoffset]::UtcNow){throw 'Invalid approval'}
   $matches=@($approval.ManualCandidates|Where-Object Container -CEQ $r.container)
   if($matches.Count -ne 1){throw 'Exactly one approved candidate required'}
   $candidate=[string]$matches[0].CandidateImage;$repo=$repos[$r.container]
   if($candidate -cnotmatch ('^'+[regex]::Escape($repo)+'@sha256:[a-f0-9]{64}$')){throw 'Invalid approved immutable reference'}
   $stage='ContainerIdentity'
   $current=docker.exe --context desktop-linux inspect $r.container --format '{{.Id}}'
   if($LASTEXITCODE -ne 0 -or $current -cne $r.containerId){throw 'Container identity changed'}
   $stage='RegistryCandidate'
   if($r.kind -ceq 'digest'){
    # Resolve the approved immutable index, never the redundant child reference.
    $approvedDigest=($candidate -split '@',2)[1]
    $approvedInfo=Read-Registry $candidate
    $approvedResolved=@($approvedInfo | Where-Object {$_ -cmatch '^Digest:\s+sha256:[a-f0-9]{64}\s*$'} | ForEach-Object {($_ -split '\s+')[1]})
    if($approvedResolved.Count -ne 1 -or $approvedResolved[0] -cne $approvedDigest){throw 'Approved index identity mismatch'}
    if($r.remote -cne $approvedDigest){
     $stage='ApprovedPlatformMapping'
     $indexRaw=Read-Registry $candidate -Raw
     $index=($indexRaw -join "`n")|ConvertFrom-Json -AsHashtable
     if(-not (Test-ApprovedPlatformDigest $approvedDigest $r.remote $index)){throw 'Dashboard candidate differs from approved AMD64 manifest'}
    }
   }else{
    # Preserve strict mutable tag resolution for the existing tag route.
    $reference="${repo}:$($r.remote)"
    $raw=Read-Registry $reference
    $digests=@($raw | Where-Object {$_ -cmatch '^Digest:\s+sha256:[a-f0-9]{64}\s*$'} | ForEach-Object {($_ -split '\s+')[1]})
    if($digests.Count -ne 1){throw 'Registry digest resolution ambiguous'}
    if("$repo@$($digests[0])" -cne $candidate){throw 'Dashboard candidate differs from approved digest'}
   }
   $stage='SourceAndContext'
   if((Get-FileHash "$root\Invoke-WUD-ProductionCoordinator.ps1").Hash -cne 'B0DBE7A4EED1DF1167C7377945FBC16FC1C986BF210A94A6EEA03890DD3CDF46' -or (Get-FileHash "$root\Invoke-WUDManagedUpdates.ps1").Hash -cne 'A3374A753D2E5AEA5CFA374F309EA8F4A30E755FA5C15AF5FCFB1D7036B76678'){throw 'Coordinator or dispatcher drift'}
   if((docker.exe context show) -cne 'desktop-linux' -or $LASTEXITCODE -ne 0){throw 'Unexpected Docker context'}
   $before=@(Get-ChildItem "$root\attempt-journal" -File | Select-Object -ExpandProperty Name)
   $stage='Deployment'
   $started=$true
   & (Join-Path $PSHOME 'pwsh.exe') -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$root\Invoke-WUD-ProductionCoordinator.ps1" -Action DeployApproved -Container $r.container -CandidateImage $candidate
   $exit=$LASTEXITCODE
   $new=@(Get-ChildItem "$root\attempt-journal" -File | Where-Object Name -NotIn $before)
   if($exit -ne 0 -or $new.Count -ne 1){throw 'Deployment failed or outcome uncertain'}
   $j=Get-Content -LiteralPath $new[0].FullName -Raw|ConvertFrom-Json -AsHashtable
   $receiptRoot=[IO.Path]::GetFullPath("$root\managed-receipts")+'\';$receipt=[IO.Path]::GetFullPath([string]$j.Receipt)
   if(!$receipt.StartsWith($receiptRoot,[StringComparison]::OrdinalIgnoreCase) -or $j.Container -cne $r.container -or $j.CandidateImage -cne $candidate){throw 'Receipt identity mismatch'}
   $stage='TerminalReceipt'
   $record=Get-Content -LiteralPath $receipt -Raw|ConvertFrom-Json -AsHashtable
   if($record.Status -cne 'Healthy' -or $record.Container -cne $r.container -or $record.Candidate -cne $j.CandidateId -or (Test-Path "$root\deployment-blocked.json")){throw 'Healthy receipt not verified'}
   $status='Healthy';$detail='Verified managed receipt';$stage='Complete'
  }catch{if($started){$status='FailedOrUncertain'};$detail=$_.Exception.Message;Write-Warning $detail}
  $result=@{id=$id;status=$status;at=[datetimeoffset]::UtcNow.ToString('o');stage=$stage}
  # Persist only a controlled stage name, never credentials, request MAC or raw stderr.
  if($status -cne 'Healthy'){$result.reasonCode="${stage}Failed"}
  $result|ConvertTo-Json -Compress|Set-Content -LiteralPath "$response.tmp" -Encoding utf8
  Move-Item -LiteralPath "$response.tmp" -Destination $response
  Move-Item -LiteralPath $f.FullName -Destination (Join-Path $BridgeRoot "processed\$id.json")
  Write-Host "$id $status"
 }
}finally{$lock.Dispose()}
