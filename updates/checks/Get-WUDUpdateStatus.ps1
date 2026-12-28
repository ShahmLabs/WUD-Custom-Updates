[CmdletBinding()]
param([switch]$CheckRegistry)
$ErrorActionPreference = 'Stop'
$root = 'D:\Docker\Maintenance\WUD-Custom-Updates'
$lock = $null
try {
    $lock = [IO.File]::Open((Join-Path $root 'update-report.lock'),[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
} catch { throw 'Another update report is running' }
try {
    $policy = @(Get-Content (Join-Path $root 'update-policy.json') -Raw | ConvertFrom-Json -AsHashtable)
    $bases = @(Get-Content (Join-Path $root 'upstream-baselines.json') -Raw | ConvertFrom-Json -AsHashtable)
    $ids = @(docker.exe ps -q)
    if ($LASTEXITCODE -ne 0 -or $ids.Count -eq 0) { throw 'Docker inventory unavailable' }
    $live = @(docker.exe inspect @ids | ConvertFrom-Json -AsHashtable -Depth 100)
    if ($LASTEXITCODE -ne 0) { throw 'Docker inspection failed' }
    $checks = @{}
    if ($CheckRegistry) {
        foreach ($b in $bases) {
            $remote = @(docker.exe buildx imagetools inspect $b.Upstream 2>&1)
            $code = $LASTEXITCODE
            $match = @($remote | ForEach-Object { [string]$_ } | Where-Object { $_ -match '^Digest:\s+sha256:[a-f0-9]{64}\s*$' })
            $digest = if ($match.Count -eq 1) { ($match[0] -split '\s+')[1] } else { $null }
            $repo = $b.Upstream -replace ':[^/:]+$',''
            $known = @($b.BaseDigests | Where-Object { $_ -like "$repo@sha256:*" })
            $status = if ($code -ne 0 -or -not $digest -or $known.Count -ne 1) { 'RegistryCheckUnresolved' } elseif ($known[0] -eq "$repo@$digest") { 'UpstreamUnchanged' } else { 'UpstreamDigestChangedReview' }
            $checks[$b.Upstream] = @{ Status=$status; RemoteDigest=$digest; Baseline=$known }
        }
    }
    $rows = foreach ($c in $live) {
        $name = $c.Name.TrimStart('/')
        $p = @($policy | Where-Object { $_.Container -eq $name })
        $mode = if ($p.Count -eq 1) { $p[0].Mode } else { 'Unclassified' }
        $source = if ($p.Count -eq 1) { $p[0].Source } else { $null }
        $status = switch ($mode) {
            'CustomUpstream' { if ($source -and $checks.ContainsKey($source)) { $checks[$source].Status } else { 'RegistryCheckNotRun' } }
            'NativeAIO' { 'NativeUpdaterNotQueried' }
            'LocalSource' { 'SourceReviewPending' }
            'CustomSourcePending' { 'SourceReviewPending' }
            'Unclassified' { 'PolicyMissing' }
            default { 'WudRegistryResultNotQueried' }
        }
        [ordered]@{ Container=$name; Health=$c.State.Health.Status; Image=$c.Config.Image; Mode=$mode; UpdateStatus=$status }
    }
    $missing = @($policy | Where-Object { $_.Container -notin @($rows.Container) } | ForEach-Object { $_.Container })
    $report = [ordered]@{ Timestamp=(Get-Date).ToString('o'); Running=$live.Count; Healthy=@($rows | Where-Object { $_.Health -eq 'healthy' }).Count; Missing=$missing; RegistryChecks=$checks; Containers=@($rows) }
    $path = Join-Path $root 'update-status.json'
    $temp = "$path.tmp"
    ConvertTo-Json -InputObject $report -Depth 30 | Set-Content -LiteralPath $temp -Encoding utf8
    Move-Item -LiteralPath $temp -Destination $path -Force
    $rows | ForEach-Object { [pscustomobject]$_ } | Format-Table Container,Health,Mode,UpdateStatus -AutoSize
    Write-Host "Report: $path"
} finally { $lock.Dispose() }
