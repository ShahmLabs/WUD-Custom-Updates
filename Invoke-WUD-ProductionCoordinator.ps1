#requires -Version 7.0
[CmdletBinding()]
param([ValidateSet('Scheduled','Plan','Prepare','DeployApproved')][string]$Action='Plan',[string]$Container,[string]$CandidateImage)
$ErrorActionPreference='Stop'
$root='D:\Docker\Maintenance\WUD-Custom-Updates'
$dispatcher=Join-Path $root 'Invoke-WUDManagedUpdates.ps1'
$pwsh=(Get-Process -Id $PID).Path
$runRoot=Join-Path $root 'coordinator-runs'
New-Item -ItemType Directory -Path $runRoot -Force | Out-Null
$runLock=[IO.File]::Open((Join-Path $root 'coordinator.lock'),'OpenOrCreate','ReadWrite','None')
$stamp=Get-Date -Format yyyyMMdd-HHmmss-fff
$log=Join-Path $runRoot "$stamp.log"
function Dispatch([string[]]$Arguments){
 & $pwsh -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $dispatcher @Arguments 2>&1 | Tee-Object -FilePath $log -Append | Out-Host
 if($LASTEXITCODE -ne 0){throw "Dispatcher failed: $($Arguments[1]); see $log"}
}
function GetPlan {
 $statusPath=Join-Path $root 'registry-status.json'
 if(-not (Test-Path $statusPath)){throw 'Run Scheduled or Scan first'}
 if((Get-Item $statusPath).LastWriteTimeUtc -lt [datetime]::UtcNow.AddHours(-2)){throw 'Registry inventory older than 2 hours; run Scheduled to refresh'}
 $rows=@(Get-Content $statusPath -Raw | ConvertFrom-Json -AsHashtable)
 $policy=@(Get-Content (Join-Path $root 'update-policy.json') -Raw | ConvertFrom-Json -AsHashtable)
 if($rows.Count -ne $policy.Count -or @($rows.Container | Sort-Object -Unique).Count -ne $policy.Count -or @(Compare-Object @($rows.Container | Sort-Object) @($policy.Container | Sort-Object)).Count){throw 'Inventory coverage mismatch'}
 foreach($r in $rows){
  $n=$r.Container;$candidate=$null;$route='ManualReviewRequired'
  if($r.Mode -eq 'NativeAIO'){$route='NativeAIOOnly'}
  elseif($r.Mode -in @('CustomUpstream','CustomSourcePending','LocalSource')){$route='CustomBuildReview'}
  elseif($n -in @('databases-redis-1','databases-postgres-1','photoprism-mariadb')){$route='DatabaseMigrationReview'}
  elseif($n -in @('local-sonarr','local-prowlarr','qbittorrent','open-webui')){
   $route=if($n -eq 'open-webui'){'AutomaticPolicyGated'}else{'ManualApprovalGated'}
   if($r.Health -eq 'healthy' -and $r.Status -eq 'DigestChangedReview' -and $r.RemoteDigest -match '^sha256:[a-f0-9]{64}$'){$candidate=($r.Source -replace ':[^/:]+$','')+'@'+$r.RemoteDigest}
  }
  [pscustomobject]@{Container=$n;Health=$r.Health;Status=$r.Status;Route=$route;Candidate=$candidate}
 }
}
function Prepare([string]$name,[string]$candidate){
 if($name -notin @('local-sonarr','local-prowlarr','qbittorrent','open-webui')){throw 'No approved generic recovery mapping'}
 if(Test-Path (Join-Path $root 'deployment-blocked.json')){throw 'Persistent circuit breaker active'}
 $plan=@(GetPlan | Where-Object Container -ceq $name)
 if($plan.Count -ne 1 -or -not $plan[0].Candidate -or $plan[0].Candidate -cne $candidate){throw 'Candidate does not match current registry inventory'}
 & docker.exe pull $candidate
 if($LASTEXITCODE -ne 0){throw 'Immutable image pull failed'}
 Dispatch @('-Action','Preflight','-Container',$name,'-CandidateImage',$candidate)
}
try {
 if($Action -eq 'Scheduled'){
  Dispatch @('-Action','Scan')
 }
 # WUD_RECONCILIATION_V1: independent daemon inventory before any candidate pull or deployment.
 if($Action -in @('Scheduled','Prepare','DeployApproved')){
  & (Join-Path $root 'Invoke-WUD-Reconciliation.ps1') -CoordinatorOwnsLock
 }
 $plan=@(GetPlan)
 $plan | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $runRoot "$stamp.plan.json") -Encoding utf8
 $plan | Format-Table Container,Health,Status,Route,Candidate -AutoSize
 if($Action -in @('Prepare','DeployApproved')){
  if(-not $Container -or -not $CandidateImage){throw 'Specify Container and immutable CandidateImage'}
  if($Action -eq 'DeployApproved'){
   $approvalPath=Join-Path $root 'production-deployment-approved.json'
   if(-not (Test-Path $approvalPath)){throw 'Production deployment not authorized'}
   $a=Get-Content $approvalPath -Raw | ConvertFrom-Json -AsHashtable -DateKind String
   if($a.Enabled -isnot [bool] -or -not $a.Enabled -or $a.Schema -ne 1 -or [datetimeoffset]::Parse([string]$a.ExpiresUtc,[Globalization.CultureInfo]::InvariantCulture) -le [datetimeoffset]::UtcNow -or @($a.ManualCandidates | Where-Object {$_.Container -ceq $Container -and $_.CandidateImage -ceq $CandidateImage}).Count -ne 1){throw 'Manual candidate approval missing, invalid or expired'}
  }
  Prepare $Container $CandidateImage
  if($Action -eq 'DeployApproved'){Dispatch @('-Action','Deploy','-Container',$Container,'-CandidateImage',$CandidateImage,'-ConfirmDeploy')}
 }
 if($Action -eq 'Scheduled'){
  $ap=Join-Path $root 'production-deployment-approved.json'
  if(Test-Path $ap){
   $a=Get-Content $ap -Raw | ConvertFrom-Json -AsHashtable -DateKind String
   if($a.Schema -eq 1 -and $a.Enabled -is [bool] -and $a.Enabled -and $a.AutomaticOpenWebUI -is [bool] -and $a.AutomaticOpenWebUI -and [datetimeoffset]::Parse([string]$a.ExpiresUtc,[Globalization.CultureInfo]::InvariantCulture) -gt [datetimeoffset]::UtcNow){
    $candidate=@($plan | Where-Object Container -ceq 'open-webui')[0].Candidate
    if($candidate){
     if(@($plan | Where-Object {$_.Health -ne 'healthy' -or $_.Status -in @('RegistryCheckFailed','CheckFailed','LocalDigestUnavailable','Unresolved')}).Count){throw 'Automatic update withheld: infrastructure or registry verification incomplete'}
     Prepare 'open-webui' $candidate;Dispatch @('-Action','Deploy','-Container','open-webui','-CandidateImage',$candidate,'-ConfirmDeploy')}
   }
  }else{Write-Host 'Scheduled inventory only: production authorization absent'}
  # Only coordinator-generated logs/plans, never deployment receipts or recovery images.
  $old=@(Get-ChildItem -LiteralPath $runRoot -File | Where-Object {$_.Name -match '^\d{8}-\d{6}-\d{3}\.(log|plan\.json)$' -and -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint)} | Sort-Object LastWriteTimeUtc -Descending | Select-Object -Skip 60 | Where-Object LastWriteTimeUtc -lt ([datetime]::UtcNow.AddDays(-30)))
  foreach($f in $old){Remove-Item -LiteralPath $f.FullName -ErrorAction Stop}
 }
}finally{$runLock.Dispose()}
