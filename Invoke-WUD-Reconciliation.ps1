#requires -Version 7.0
[CmdletBinding()]
param([ValidateSet('Report','CleanupFixtures')][string]$Action='Report',[switch]$CoordinatorOwnsLock)
$ErrorActionPreference='Stop'
# Production candidate: bounded retry for genuine Windows sharing violations only.
function Open-WUDExclusiveLock([string]$Path,[int]$TimeoutSeconds=30){
 $timer=[Diagnostics.Stopwatch]::StartNew()
 while($true){
  try{return [IO.File]::Open($Path,'OpenOrCreate','ReadWrite','None')}
  catch [System.IO.IOException]{
   $code=$_.Exception.HResult -band 0xffff
   if($code -notin @(32,33) -or $timer.Elapsed.TotalSeconds -ge $TimeoutSeconds){throw}
   Start-Sleep -Milliseconds 250
  }
 }
}

$root='D:\Docker\Maintenance\WUD-Custom-Updates'
$co=$null;$lock=$null
function Docker([string[]]$Arguments){
 $si=[Diagnostics.ProcessStartInfo]::new((Get-Command docker.exe -CommandType Application | Select-Object -First 1).Source)
 $si.UseShellExecute=$false;$si.CreateNoWindow=$true;$si.RedirectStandardOutput=$true;$si.RedirectStandardError=$true
 foreach($a in $Arguments){$si.ArgumentList.Add($a)}
 $p=[Diagnostics.Process]::new();$p.StartInfo=$si
 try{if(-not $p.Start()){throw 'Docker process start failed'};$o=$p.StandardOutput.ReadToEndAsync();$e=$p.StandardError.ReadToEndAsync();if(-not $p.WaitForExit(60000)){try{$p.Kill($true)}catch{};throw 'Docker command timed out; daemon state uncertain'};if(-not [Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($o,$e),5000)){throw 'Docker output timeout'};if($p.ExitCode -ne 0){throw "Docker command failed: $($Arguments[0]) (exit $($p.ExitCode))"};$o.Result.Trim()}finally{$p.Dispose()}
}
function ReadJson($path){Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable}
try{
 if(-not $CoordinatorOwnsLock){$co=(Open-WUDExclusiveLock (Join-Path $root 'coordinator.lock'))}
 $lock=(Open-WUDExclusiveLock (Join-Path $root 'managed-update.lock'))
 $issues=[Collections.Generic.List[string]]::new();$receipts=[Collections.Generic.List[object]]::new()
 $receiptRoot=[IO.Path]::GetFullPath((Join-Path $root 'managed-receipts'))+[IO.Path]::DirectorySeparatorChar
 $journal=Join-Path $root 'attempt-journal'
 if(-not (Test-Path -LiteralPath $journal -PathType Container)){throw 'Attempt journal missing'}
 if((Get-Item -LiteralPath $journal).Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'Unsafe journal directory'}
 $breaker=Join-Path $root 'deployment-blocked.json'
 if(Test-Path -LiteralPath $breaker){$issues.Add('Persistent production circuit breaker present')}
 foreach($f in Get-ChildItem -LiteralPath $journal -Force -File){
  try{
   if($f.Name -notmatch '^[0-9A-F]{64}-[0-9a-f]{32}\.json$' -or ($f.Attributes -band [IO.FileAttributes]::ReparsePoint)){throw 'Unexpected journal entry'}
   $j=ReadJson $f.FullName;$rpath=[IO.Path]::GetFullPath([string]$j.Receipt)
   if(-not $rpath.StartsWith($receiptRoot,[StringComparison]::OrdinalIgnoreCase) -or [IO.Path]::GetFileName($rpath) -ne 'receipt.json'){throw 'Invalid receipt path'}
   $r=ReadJson $rpath
   if($r.Container -cne $j.Container -or $r.Candidate -cne $j.CandidateId){throw 'Receipt identity mismatch'}
   if($r.Status -notin @('Healthy','RollbackHealthy')){$issues.Add("Unresolved transaction: $($j.Container) / $($r.Status) / $rpath")}
   $receipts.Add([pscustomobject]@{Container=$r.Container;Status=$r.Status;RecoveryTag=$r.RecoveryTag;Receipt=$rpath})
  }catch{$issues.Add("Unreadable or invalid reservation: $($f.Name)")}
 }
 $policy=@(ReadJson (Join-Path $root 'update-policy.json'))
 $ids=@((Docker @('ps','-aq','--no-trunc')) -split '\r?\n' | Where-Object {$_})
 $containers=@();if($ids.Count){$containers=@((Docker (@('container','inspect')+$ids)) | ConvertFrom-Json -AsHashtable)}
 $inventory=@(foreach($c in $containers){[pscustomobject]@{Name=$c.Name.TrimStart('/');ImageId=$c.Image;ImageReference=$c.Config.Image;State=$c.State.Status;Health=$c.State.Health.Status;Project=$c.Config.Labels.'com.docker.compose.project'}})
 foreach($p in $policy){
  $liveName=if($p.Container -ceq 'nginx-proxy-manager' -and $p.Project -ceq 'local-proxy'){'local-nginx-proxy-manager'}else{$p.Container}
  $containerMatches=@($inventory | Where-Object Name -ceq $liveName);if($containerMatches.Count -ne 1 -or $containerMatches[0].State -ne 'running' -or $containerMatches[0].Health -ne 'healthy'){$issues.Add("Production container missing or not healthy: $($p.Container)")}}
 $images=@((Docker @('image','ls','--no-trunc','--format','{{json .}}')) -split '\r?\n' | Where-Object {$_} | ForEach-Object {$_ | ConvertFrom-Json -AsHashtable})
 $fixtureTags=@($images | Where-Object {$_.Repository -ceq 'local/wud-transaction-fixture' -and $_.Tag -cmatch '^[0-9a-f]{12}-(ok|blocked)-(old|new)$'})
 $cleanup=@();$removed=@()
 foreach($im in $fixtureTags){
  $run=($im.Tag -split '-')[0];$tag=$im.Repository+':'+$im.Tag
  $dirs=@(Get-ChildItem -LiteralPath $root -Directory | Where-Object {$_.Name -in @("transaction-test-$run","live-kuma-transaction-$run") -and -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint)})
  if($dirs.Count -ne 1){continue}
  if($dirs[0].LastWriteTimeUtc -gt [datetime]::UtcNow.AddDays(-7)){continue}
  if(@($inventory | Where-Object {$_.ImageId -eq $im.ID -or $_.ImageReference -ceq $tag}).Count){continue}
  # Never remove an image ID, never force, and never touch a production recovery tag.
  $cleanup+=$tag
 }
 if($Action -eq 'CleanupFixtures'){
  if($issues.Count){throw 'Cleanup withheld while production reconciliation is incomplete'}
  if(Test-Path (Join-Path $root 'production-deployment-approved.json')){throw 'Fixture cleanup requires production authorization absent'}
  foreach($tag in $cleanup){$null=Docker @('image','rm',$tag);$removed+=$tag}
 }
 $report=@{AtUtc=[datetime]::UtcNow.ToString('o');DeploymentAllowed=($issues.Count -eq 0);Issues=@($issues.ToArray());ProductionCount=$policy.Count;Inventory=$inventory;AttemptReceipts=@($receipts.ToArray());RecoveryImages=@($images | Where-Object Repository -ceq 'local/update-recovery');EligibleFixtureTags=$cleanup;RemovedFixtureTags=$removed}
 $reportDir=Join-Path $root 'reconciliation';New-Item -ItemType Directory -Path $reportDir -Force | Out-Null
 $file=Join-Path $reportDir ('report-'+(Get-Date -Format yyyyMMdd-HHmmss-fff)+'.json');$report | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $file -Encoding utf8
 Write-Host "RECONCILIATION: $($issues.Count) blocking findings; $($cleanup.Count) eligible fixture tags; $($removed.Count) removed"
 foreach($issue in $issues){Write-Host "BLOCK: $issue"}
 Write-Host "REPORT: $file"
 if($issues.Count){throw 'Reconciliation incomplete; deployment withheld. No breaker or attempt reservation cleared.'}
}finally{if($lock){$lock.Dispose()};if($co){$co.Dispose()}}
