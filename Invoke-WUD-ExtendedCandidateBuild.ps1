#requires -Version 7.0
[CmdletBinding()]
param([ValidateSet('Plan','Build')][string]$Action='Plan',[ValidateSet('Kuma','Chunk','CUDA')][string]$Target='Kuma')
$ErrorActionPreference='Stop'
$root='D:\Docker\Maintenance\WUD-Custom-Updates'
$locks=[Collections.Generic.List[IDisposable]]::new()
function ReadJson($p){Get-Content -LiteralPath $p -Raw | ConvertFrom-Json -AsHashtable}
function SaveJson($p,$v){ConvertTo-Json -InputObject $v -Depth 40 | Set-Content "$p.tmp" -Encoding utf8; Move-Item -LiteralPath "$p.tmp" -Destination $p -Force}
function Docker([string[]]$a,[int]$seconds,[string]$log){
 $si=[Diagnostics.ProcessStartInfo]::new();$si.FileName=(Get-Command docker.exe -CommandType Application).Source;$si.UseShellExecute=$false;$si.RedirectStandardOutput=$true;$si.RedirectStandardError=$true
 foreach($arg in $a){$si.ArgumentList.Add($arg)}
 $p=[Diagnostics.Process]::Start($si)
 try{$o=$p.StandardOutput.ReadToEndAsync();$e=$p.StandardError.ReadToEndAsync();if(-not $p.WaitForExit($seconds*1000)){try{$p.Kill($true)}catch{};throw 'Docker deadline exceeded; daemon state uncertain. Journal retained.'};$out=$o.GetAwaiter().GetResult();$err=$e.GetAwaiter().GetResult();if($log){[IO.File]::AppendAllText($log,"$out`n$err`n")};if($p.ExitCode -ne 0){throw "Docker exit $($p.ExitCode); inspect build log"};return $out}finally{$p.Dispose()}
}
try{
 foreach($name in @('coordinator.lock','managed-update.lock')){$locks.Add([IO.File]::Open("$root\$name",'OpenOrCreate','ReadWrite','None'))}
 if(Test-Path "$root\deployment-blocked.json"){throw 'Deployment circuit breaker active'}
 $store="$root\extended-builds";New-Item -ItemType Directory -Path $store -Force | Out-Null
 if(Test-Path "$store\in-progress.json"){throw 'Unresolved build journal. Reconcile BuildKit before clearing it.'}
 $policy=@(ReadJson "$root\custom-build-policy.json");$bases=@(ReadJson "$root\custom-build-base-lock.json")
 $name=@{Kuma='local-uptime-kuma';Chunk='local-whispersubs-chunk-proxy';CUDA='local-whispersubs-gpu-worker'}[$Target]
 $d=@($policy|Where-Object {$_.Containers -contains $name});if($d.Count -ne 1){throw 'Source mapping mismatch'};$d=$d[0]
 $df=Join-Path $d.Context $d.Dockerfile
 if((Get-FileHash -LiteralPath $df).Hash -ne $d.DockerfileSHA256){throw 'Dockerfile drift; review source before building'}
 function Pin($ref){$b=@($bases|Where-Object Source -CEQ $ref);if($b.Count -ne 1 -or $b[0].PinnedReference -notmatch '@sha256:[a-f0-9]{64}$'){throw "Invalid base lock: $ref"};$b[0].PinnedReference}
 $argsMap=[ordered]@{};$source=Get-Content -LiteralPath $df -Raw
 if($Target -eq 'CUDA'){
  foreach($k in $d.ProposedBuildArguments.Keys){$argsMap[$k]=[string]$d.ProposedBuildArguments[$k]}
  foreach($k in $d.VerifiedRuntimeArguments.Keys){$argsMap[$k]=[string]$d.VerifiedRuntimeArguments[$k]}
  foreach($k in @('BUILD_IMAGE','RUNTIME_IMAGE')){$argsMap[$k]=Pin $argsMap[$k]}
  if($argsMap.WHISPER_CMAKE_FLAGS -notmatch 'GGML_CUDA=ON' -or $argsMap.INSTALL_VULKAN -ne 'false'){throw 'CUDA configuration invalid'}
 }else{
  $ref=if($Target -eq 'Kuma'){'louislam/uptime-kuma:2'}else{'python:3.15-slim'}
  $pattern='(?m)^(\s*FROM\s+)'+[regex]::Escape($ref)+'(?=\s|$)';if([regex]::Matches($source,$pattern).Count -ne 1){throw 'Unexpected FROM definition'}
  $source=[regex]::Replace($source,$pattern,('${1}'+(Pin $ref)))
 }
 # Explicit minimal contexts prevent sending unrelated Compose secrets or media to BuildKit.
 $inputs=switch($Target){Kuma{@('patch-kuma.js')};Chunk{@()};CUDA{@('adapter.py','entrypoint.sh')}}
 $hashes=[ordered]@{};foreach($f in $inputs){$p=Join-Path $d.Context $f;$item=Get-Item -LiteralPath $p;if($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)){throw 'Unsafe source input'};$hashes[$f]=(Get-FileHash -LiteralPath $p).Hash}
 $recipe=[ordered]@{Target=$Target;Dockerfile=$source;Arguments=$argsMap;Inputs=$hashes;Platform='linux/amd64'}
 $fingerprint=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $recipe -Depth 20 -Compress)))).ToLowerInvariant()
 $tag="local/wud-extended-candidate:$($Target.ToLowerInvariant())-$($fingerprint.Substring(0,20))"
 $receipt="$store\$fingerprint.json"
 Write-Host "PLAN: $Target -> $tag"
 if($Action -eq 'Plan'){return}
 if(Test-Path $receipt){throw 'This recipe has already been attempted. Review its receipt before any new build.'}
 $work=Join-Path $store $fingerprint;New-Item -ItemType Directory -Path $work | Out-Null
 foreach($f in $inputs){Copy-Item -LiteralPath (Join-Path $d.Context $f) -Destination (Join-Path $work $f);if((Get-FileHash (Join-Path $work $f)).Hash -ne $hashes[$f]){throw 'Source changed during copy'}}
 [IO.File]::WriteAllText((Join-Path $work 'Dockerfile'),$source,[Text.UTF8Encoding]::new($false))
 $r=[ordered]@{Recipe=$recipe;Fingerprint=$fingerprint;Tag=$tag;Status='Started';StartedUtc=[datetime]::UtcNow.ToString('o');Deployable=$false}
 SaveJson $receipt $r;SaveJson "$store\in-progress.json" $r
 $log="$work\build.log"
 $a=@('buildx','build','--load','--platform','linux/amd64','--progress','plain','--tag',$tag,'--file',"$work\Dockerfile")
 foreach($k in $argsMap.Keys){$a+=@('--build-arg',"$k=$($argsMap[$k])")};$a+=@($work)
 try{
  $null=Docker $a 2700 $log
  $image=(Docker @('image','inspect','--format','{{.Id}}',$tag) 60 $log).Trim();if($image -notmatch '^sha256:[a-f0-9]{64}$'){throw 'Invalid candidate image ID'}
  $r.ImageId=$image;$r.Status='Built_ValidationPending';$r.CompletedUtc=[datetime]::UtcNow.ToString('o');SaveJson $receipt $r;Remove-Item -LiteralPath "$store\in-progress.json"
  Write-Host "BUILT: $tag | $image | NOT DEPLOYABLE"
 }catch{$r.Status='FailedOrInterrupted';$r.Error=$_.Exception.Message;SaveJson $receipt $r;throw}
}finally{foreach($l in $locks){$l.Dispose()}}
