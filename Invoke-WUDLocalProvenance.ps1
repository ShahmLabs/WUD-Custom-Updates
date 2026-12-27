#requires -Version 7.0
[CmdletBinding()]
param([switch]$VerifyOnly)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
$root='D:\Docker\Maintenance\WUD-Custom-Updates'
$out=Join-Path $root 'local-image-provenance.json'
$history=Join-Path $root 'provenance-history'

function Invoke-WudDocker([string[]]$a){$o=& docker.exe --context desktop-linux @a 2>&1;if($LASTEXITCODE -ne 0){throw "Docker failed: $($a -join ' ')"};($o|ForEach-Object {[string]$_}) -join "`n"}
function Hash-InContainer([string]$container,[string]$path){
 $v=(Invoke-WudDocker @('exec',$container,'sha256sum',$path)).Trim(); if($v -notmatch '^([0-9a-fA-F]{64})\s'){throw "Cannot hash $path"};$Matches[1].ToUpperInvariant()
}
$wudExpected=[ordered]@{
 '/home/node/app/Request-ManagedUpdate.cjs'='A8422F5E12EC8F862D249D68DAB6B92E177DB8CB085B182D6F30DDA0B0695408'
 '/home/node/app/dist/registries/DockerRegistryV2.js'='9374BE7419734EB8DEDD5D533751569D0EBBDF5E34BC6F8CC3EB960640FEFBBD'
 '/home/node/app/dist/registries/Registry.js'='AA157AA83F57B1C4CCB507CB5978FA8F7DC017BE6F35BE53B97437AFB8CF1096'
 '/home/node/app/dist/triggers/providers/command/Command.js'='DEF2117B2F2CEED190A09BC569163085FE53CC91AC37C6D089E7C70371D0A257'
 '/home/node/app/dist/watchers/providers/docker/Docker.js'='41D67CB7C8CBB155B624F8F26F45BCCAF0DD355747A698EF3900AD952CB9A3CC'
 '/home/node/app/ui/js/386.e1d93fe4.js'='A3CAA3ABC68E6986EF6D6557257F0DFA6A66D8D992A284E1756B8DED05041E42'
}
$ids=@((Invoke-WudDocker @('ps','-aq','--no-trunc')) -split '\r?\n' | Where-Object {$_})
$containers=@();if($ids.Count){$containers=@((Invoke-WudDocker (@('container','inspect')+$ids))|ConvertFrom-Json -AsHashtable -Depth 100)}
$rows=[Collections.Generic.List[object]]::new()
foreach($c in $containers){
 $ref=[string]$c.Config.Image
 if($ref -notmatch '^(local/|wud-events-watcher(?:$|:))'){continue}
 $im=@((Invoke-WudDocker @('image','inspect',[string]$c.Image))|ConvertFrom-Json -AsHashtable -Depth 100)[0]
 $name=[string]$c.Name; if($name.StartsWith('/')){$name=$name.Substring(1)}
 $status='PinnedImageIdentity_SourceBuildUnverified';$verified=@{}
 if($name -ceq 'wud'){
  if([string]$c.Image -cne 'sha256:4943341d0e502f32e958711e66dc0b615b1e7a29ee69ba1358b9a99aa704c2b8'){throw 'WUD image identity drift while generating provenance'}
  foreach($p in $wudExpected.Keys){$got=Hash-InContainer 'wud' $p;if($got -cne $wudExpected[$p]){throw "WUD runtime provenance mismatch: $p"};$verified[$p]=$got}
  $status='VerifiedRuntimeFiles'
 }
 $rows.Add([pscustomobject]@{
  Container=$name;ImageReference=$ref;ImageId=[string]$c.Image;ImageCreated=[string]$im.Created;RepoTags=@($im.RepoTags);RepoDigests=@($im.RepoDigests);Status=$status;UpdateAuthorized=$false;VerifiedRuntimeSources=$verified
 })
}
$doc=[ordered]@{Schema=1;GeneratedAtUtc=[datetimeoffset]::UtcNow.ToString('o');Rule='Local tags are never treated as build provenance. Immutable image identity is pinned. Updates remain unauthorized unless a verified build/source attestation exists.';Images=@($rows)}
if(@($rows | Where-Object Container -CEQ 'wud').Count -ne 1){throw 'WUD provenance row missing or duplicated'}
if($VerifyOnly){Write-Host 'PASS: provenance generation preflight, no files written.';return}
New-Item -ItemType Directory -Path $history -Force | Out-Null
$bytes=[Text.UTF8Encoding]::new($false).GetBytes(($doc|ConvertTo-Json -Depth 30)+"`r`n")
$tmp="$out.$([Environment]::ProcessId).tmp";[IO.File]::WriteAllBytes($tmp,$bytes);if(Test-Path $out){$bak=Join-Path $history ('local-image-provenance-'+(Get-Date -Format yyyyMMdd-HHmmss-fff)+'.json');[IO.File]::Replace($tmp,$out,$bak)}else{Move-Item -LiteralPath $tmp -Destination $out}
Write-Host "PROVENANCE: $out"
$doc.Images|Format-Table Container,Status,UpdateAuthorized -AutoSize
