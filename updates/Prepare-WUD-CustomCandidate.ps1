#requires -Version 7.0
[CmdletBinding()]
param([Parameter(Mandatory)][ValidateSet('private-coredns','rustdesk-hbbs','rustdesk-hbbr')][string]$Container,[Parameter(Mandatory)][ValidatePattern('^sha256:[a-f0-9]{64}$')][string]$Digest)
$ErrorActionPreference='Stop'
$root='D:\Docker\Maintenance\WUD-Custom-Updates'
$lock=[IO.File]::Open((Join-Path $root 'managed-update.lock'),'OpenOrCreate','ReadWrite','None')
try{
 if(Test-Path (Join-Path $root 'deployment-blocked.json')){throw 'Persistent deployment circuit breaker active'}
 $status=Join-Path $root 'registry-status.json'
 if((Get-Item $status).LastWriteTimeUtc -lt [datetime]::UtcNow.AddHours(-2)){throw 'Registry inventory stale'}
 $row=@(Get-Content $status -Raw | ConvertFrom-Json -AsHashtable | Where-Object Container -ceq $Container)
 if($row.Count -ne 1 -or $row[0].Mode -ne 'CustomUpstream' -or $row[0].Health -ne 'healthy' -or $row[0].RemoteDigest -cne $Digest -or $row[0].Status -ne 'DigestChangedReview'){throw 'No matching reviewed upstream change'}
 $key=if($Container -eq 'private-coredns'){'coredns'}else{'rustdesk'}
 $base=@(Get-Content (Join-Path $root 'upstream-baselines.json') -Raw | ConvertFrom-Json -AsHashtable | Where-Object Name -eq $key)
 if($base.Count -ne 1 -or $base[0].ValidationPassed -ne $true -or $base[0].UpstreamMatchesBase -ne $true -or $base[0].Upstream -cne $row[0].Source){throw 'Upstream build provenance not validated'}
 $repo=$base[0].Upstream -replace ':[^/:]+$',''
 $pinned="$repo@$Digest"
 $source=Join-Path $root "BuildSources\$key"
 $df=Join-Path $source 'Dockerfile';$probe=Join-Path $source 'health-probe'
 foreach($p in @($df,$probe)){if(-not (Test-Path -LiteralPath $p -PathType Leaf) -or ((Get-Item -LiteralPath $p).Attributes -band [IO.FileAttributes]::ReparsePoint)){throw 'Missing or unexpected build input'}}
 $lines=@(Get-Content -LiteralPath $df | ForEach-Object {$_.Trim()} | Where-Object {$_ -and -not $_.StartsWith('#')})
 if($lines.Count -ne 2 -or $lines[0] -cne ('FROM '+$base[0].Upstream) -or $lines[1] -cne 'COPY --chmod=0755 health-probe /health-probe'){throw 'Recipe differs from validated two-instruction probe overlay; no build attempted'}
 $live=@(docker.exe inspect $Container | ConvertFrom-Json -AsHashtable -Depth 100)[0];if($LASTEXITCODE -ne 0 -or $live.State.Health.Status -ne 'healthy'){throw 'Live service inspection failed'}
 $old=@(docker.exe image inspect $live.Image | ConvertFrom-Json -AsHashtable -Depth 100)[0];if($LASTEXITCODE -ne 0 -or $old.Os -ne 'linux' -or $old.Architecture -notin @('amd64','arm64')){throw 'Unsupported platform'}
 $stamp=Get-Date -Format yyyyMMdd-HHmmss-fff
 $dir=Join-Path $root "custom-candidates\$key-$stamp"
 New-Item -ItemType Directory -Path $dir | Out-Null
 Copy-Item -LiteralPath $probe -Destination (Join-Path $dir 'health-probe')
 $probeHash=(Get-FileHash -LiteralPath $probe).Hash
 if((Get-FileHash (Join-Path $dir 'health-probe')).Hash -ne $probeHash){throw 'Probe copy verification failed'}
 @("FROM $pinned",'COPY --chmod=0755 health-probe /health-probe') | Set-Content (Join-Path $dir 'Dockerfile') -Encoding ascii
 $tag="local/wud-staged-${key}:$stamp"
 & docker.exe build --pull --network none --platform "linux/$($old.Architecture)" --tag $tag $dir
 if($LASTEXITCODE -ne 0){throw 'Pinned derivative build failed'}
 $new=@(docker.exe image inspect $tag | ConvertFrom-Json -AsHashtable -Depth 100)[0];if($LASTEXITCODE -ne 0 -or $new.Os -ne $old.Os -or $new.Architecture -ne $old.Architecture){throw 'Staged platform verification failed'}
 $policy=@(Get-Content (Join-Path $root 'update-policy.json') -Raw | ConvertFrom-Json -AsHashtable | Where-Object Container -ceq $Container)
 if($policy.Count -ne 1){throw 'Custom policy missing'}
 & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File (Join-Path $root 'Invoke-WUDCustomUpdate.ps1') -Action Preflight -Project $policy[0].Project -Service $policy[0].Service -CandidateImage $tag
 if($LASTEXITCODE -ne 0){throw 'Custom candidate preflight failed'}
 @{Container=$Container;Base=$pinned;Candidate=$tag;CandidateId=$new.Id;Previous=$old.Id;ProbeSHA256=$probeHash;DockerfileSHA256=(Get-FileHash (Join-Path $dir 'Dockerfile')).Hash;Status='StagedNotDeployed'} | ConvertTo-Json | Set-Content (Join-Path $dir 'receipt.json') -Encoding utf8
 Write-Host "STAGED: $tag; no container recreated. Receipt: $dir"
}finally{$lock.Dispose()}
