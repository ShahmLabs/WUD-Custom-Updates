<#
.SYNOPSIS
Report recovery image retention or clean eligible tags under the existing policy.
.PARAMETER Action
Report is read-only for Docker. Cleanup requires verified receipts and policy approval.
.NOTES
Owner: HomeLab Docker
Schedule: \HomeLab\Docker\WUD\MaintainRecoveryRetention
Logs: retention-reports
Recovery: Restore the reviewed script from the migration checkpoint. Preserve all receipts.
#>
#requires -Version 7.0
[CmdletBinding()]
param([ValidateSet('Report','Cleanup')][string]$Action='Report')
$ErrorActionPreference='Stop'
$root='D:\Docker\Maintenance\WUD-Custom-Updates'
function ReadJson($p){Get-Content -LiteralPath $p -Raw | ConvertFrom-Json -AsHashtable}
function SafeItem($p){$i=Get-Item -LiteralPath $p -Force;if($i.Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'Reparse point encountered'};$i}
function Docker([string[]]$Arguments){
 $si=[Diagnostics.ProcessStartInfo]::new((Get-Command docker.exe -CommandType Application | Select-Object -First 1).Source)
 $si.UseShellExecute=$false;$si.CreateNoWindow=$true;$si.RedirectStandardOutput=$true;$si.RedirectStandardError=$true
 foreach($a in $Arguments){$si.ArgumentList.Add($a)}
 $p=[Diagnostics.Process]::new();$p.StartInfo=$si
 try{if(-not $p.Start()){throw 'Docker process start failed'};$o=$p.StandardOutput.ReadToEndAsync();$e=$p.StandardError.ReadToEndAsync();if(-not $p.WaitForExit(60000)){try{$p.Kill($true)}catch{};throw 'Docker command timed out; daemon state uncertain'};if(-not [Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($o,$e),5000)){throw 'Docker output timeout'};if($p.ExitCode -ne 0){throw "Docker command failed: $($Arguments[0]) (exit $($p.ExitCode))"};$o.Result.Trim()}finally{$p.Dispose()}
}
$co=$null;$lock=$null
try{
 $co=[IO.File]::Open("$root\coordinator.lock",'OpenOrCreate','ReadWrite','None')
 $lock=[IO.File]::Open("$root\managed-update.lock",'OpenOrCreate','ReadWrite','None')
 $policy=ReadJson "$root\recovery-retention-policy.json"
 foreach($k in @('ProtectUnresolvedTransactions','ProtectQuarantinedCandidates','ProtectReferencedImages','ProtectRunningContainerImages','RequireExclusiveDeploymentLock')){if($policy[$k] -ne $true){throw "Required protection disabled: $k"}}
 foreach($k in @('AllowForcedImageRemoval','AllowVolumePrune','AllowSystemPrune')){if($policy[$k] -ne $false){throw "Unsafe policy: $k"}}
 if([int]$policy.MinimumRecoveryCopiesPerService -lt 3 -or [int]$policy.MinimumRetentionDays -lt 14){throw 'Retention below safety floor'}
 foreach($f in @('deployment-blocked.json','production-deployment-approved.json')){if(Test-Path "$root\$f"){throw "Retention withheld: $f present"}}
 $receiptRoot=SafeItem "$root\managed-receipts"
 $journal=SafeItem "$root\attempt-journal"
 $map=@(ReadJson 'D:\Docker\Maintenance\Canonical-Docker-Deploy\deployment-map.json')
 $refs=[Collections.Generic.List[string]]::new()
 foreach($entry in $map){foreach($file in $entry.Files){$p=if([IO.Path]::IsPathRooted($file)){$file}else{Join-Path $entry.Directory $file};$null=SafeItem $p;$refs.Add((Get-Content -LiteralPath $p -Raw))}}
 $ids=@((Docker @('ps','-aq','--no-trunc')) -split '\r?\n' | Where-Object {$_})
 if(-not $ids.Count){throw 'No Docker containers found'}
 $containers=@((Docker (@('container','inspect')+$ids)) | ConvertFrom-Json -AsHashtable)
 $inventory=@(ReadJson "$root\update-policy.json")
 foreach($entry in $inventory){
  $proxy=$entry.Container -ceq 'nginx-proxy-manager' -and $entry.Project -ceq 'local-proxy'
  $liveName=if($proxy){'local-nginx-proxy-manager'}else{$entry.Container}
  $c=@($containers | Where-Object {$_.Name.TrimStart('/') -ceq $liveName})
  if($c.Count -ne 1 -or $c[0].State.Status -ne 'running' -or $c[0].State.Health.Status -ne 'healthy' -or
     ($proxy -and $c[0].Config.Labels.'com.docker.compose.project' -cne 'local-proxy')){throw "Unhealthy production service: $liveName"}
 }
 # Report preserves incomplete transactions without admitting them to cleanup.
 if($Action -eq 'Report'){
  $dirs=@(Get-ChildItem -LiteralPath $receiptRoot.FullName -Directory -Force)
  $holds=@(foreach($dir in $dirs){
   $null=SafeItem $dir.FullName
   $receipt=ReadJson (SafeItem (Join-Path $dir.FullName 'receipt.json')).FullName
   if($receipt.Status -notin @('Healthy','RollbackHealthy') -or $receipt.Container -notin @('local-sonarr','local-prowlarr','qbittorrent','open-webui')){
    [pscustomobject]@{Receipt=$dir.Name;Status=$receipt.Status;Container=$receipt.Container}
   }
  })
  if($holds.Count){
   $report=@{AtUtc=[datetime]::UtcNow.ToString('o');Action=$Action;Status='Held';Holds=$holds;EligibleTags=@();RemovedTags=@();ReceiptsRetained=$dirs.Count;ArchivesRetained=$true}
   $outDir=SafeItem (Join-Path $root 'retention-reports')
   $file=Join-Path $outDir.FullName ('report-'+(Get-Date -Format yyyyMMdd-HHmmss-fff)+'.json')
   $report | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $file -Encoding utf8
   Write-Warning "Retention held for unresolved or unsupported receipts. No removals. Report $file"
   return
  }
 }
 $records=@(foreach($dir in Get-ChildItem -LiteralPath $receiptRoot.FullName -Directory -Force){
  $null=SafeItem $dir.FullName;$p=Join-Path $dir.FullName 'receipt.json';$f=SafeItem $p;$r=ReadJson $p
  if($r.Status -notin @('Healthy','RollbackHealthy')){throw "Unresolved receipt: $($dir.Name)"}
  if($r.Container -notin @('local-sonarr','local-prowlarr','qbittorrent','open-webui')){throw 'Unexpected production receipt identity'}
  if($r.RecoveryTag -cnotmatch ('^local/update-recovery:'+ [regex]::Escape($r.Container) +'-[0-9]{8}-[0-9]{6}-[0-9]{3}$')){throw 'Unexpected recovery tag'}
  if($r.Previous -cnotmatch '^sha256:[a-f0-9]{64}$'){throw 'Invalid previous image ID'}
  [pscustomobject]@{Container=$r.Container;Status=$r.Status;Tag=$r.RecoveryTag;Previous=$r.Previous;Candidate=$r.Candidate;Receipt=$p;Dir=$dir.FullName;Finished=$f.LastWriteTimeUtc}
 })
 $protected=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
 foreach($j in Get-ChildItem -LiteralPath $journal.FullName -File -Force){$null=SafeItem $j.FullName;$v=ReadJson $j.FullName;$match=@($records | Where-Object {$_.Receipt -eq $v.Receipt -and $_.Container -ceq $v.Container -and $_.Candidate -ceq $v.CandidateId});if($match.Count -ne 1){throw 'Unresolved attempt reservation'};$null=$protected.Add([string]$v.CandidateId)}
 $images=@((Docker @('image','ls','--no-trunc','--format','{{json .}}')) -split '\r?\n' | Where-Object {$_} | ForEach-Object {$_ | ConvertFrom-Json -AsHashtable})
 $eligible=@();$removed=@()
 foreach($group in $records | Group-Object Container){
  $verified=0
  foreach($r in $group.Group | Sort-Object Finished -Descending){
   $im=@($images | Where-Object {($_.Repository+':'+$_.Tag) -ceq $r.Tag});if($im.Count -eq 0){continue};if($im.Count -ne 1 -or $im[0].ID -cne $r.Previous){throw 'Recovery image identity mismatch'}
   $a=SafeItem (Join-Path $r.Dir 'data.tar');$h=SafeItem (Join-Path $r.Dir 'data.sha256')
   if((Get-FileHash -LiteralPath $a.FullName).Hash -ne (Get-Content -LiteralPath $h.FullName -Raw).Trim()){throw 'Recovery archive integrity mismatch'}
   $verified++
   if($verified -le [int]$policy.MinimumRecoveryCopiesPerService){continue}
   if($r.Status -ne 'Healthy' -or $r.Finished -gt [datetime]::UtcNow.AddDays(-[int]$policy.MinimumRetentionDays)){continue}
   if($protected.Contains($r.Previous) -or @($records | Where-Object {$_.Tag -ne $r.Tag -and ($_.Previous -eq $r.Previous -or $_.Candidate -eq $r.Previous)}).Count){continue}
   if(@($containers | Where-Object {$_.Image -eq $r.Previous -or $_.Config.Image -ceq $r.Tag}).Count){continue}
   if(@($refs | Where-Object {$_.Contains($r.Tag) -or $_.Contains($r.Previous) -or $_ -match '\$\{'}).Count){continue}
   $eligible+=$r
  }
 }
 if($Action -eq 'Cleanup'){
  if($policy.Enabled -ne $true){throw 'Retention deletion disabled by policy'}
  foreach($r in $eligible){$null=Docker @('image','rm',$r.Tag);$removed+=$r.Tag}
 }
 $report=@{AtUtc=[datetime]::UtcNow.ToString('o');Action=$Action;EligibleTags=@($eligible | ForEach-Object Tag);RemovedTags=$removed;ReceiptsRetained=$records.Count;ArchivesRetained=$true}
 $dir=Join-Path $root 'retention-reports';New-Item -ItemType Directory -Path $dir -Force | Out-Null;$file=Join-Path $dir ('report-'+(Get-Date -Format yyyyMMdd-HHmmss-fff)+'.json');$report | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $file -Encoding utf8
 Write-Host "RETENTION: $($eligible.Count) eligible; $($removed.Count) removed; all archives and journals retained"
 Write-Host "REPORT: $file"
}finally{if($lock){$lock.Dispose()};if($co){$co.Dispose()}}
