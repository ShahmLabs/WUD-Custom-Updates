# Only immutable, platform-specific image-cache preparation may retry. Never retry container mutations.
function Invoke-V19DockerProcess([string[]]$Arguments,[int]$TimeoutSeconds) {
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = (Get-Command docker.exe -CommandType Application | Select-Object -First 1).Source
    $psi.UseShellExecute=$false; $psi.CreateNoWindow=$true
    $psi.RedirectStandardOutput=$true; $psi.RedirectStandardError=$true
    foreach ($part in @('--context','desktop-linux')+$Arguments) { $psi.ArgumentList.Add($part) }
    $process = [Diagnostics.Process]::new(); $process.StartInfo=$psi
    try {
        if (-not $process.Start()) { throw 'Docker process start failed.' }
        $stdoutTask=$process.StandardOutput.ReadToEndAsync(); $stderrTask=$process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($TimeoutSeconds*1000) -or -not [Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($stdoutTask,$stderrTask),5000)) {
            try { if (-not $process.HasExited) { $process.Kill($true); $null=$process.WaitForExit(5000) } } catch {}
            throw 'Docker process deadline exceeded; do not retry uncertain daemon operation.'
        }
        return @{ExitCode=$process.ExitCode;Stdout=$stdoutTask.Result;Stderr=$stderrTask.Result}
    } finally { $process.Dispose() }
}
function Assert-V19ImmutableReference([string]$Candidate) {
    if ($Candidate -cnotmatch '^ghcr\.io/open-webui/open-webui@sha256:[a-f0-9]{64}$') { throw 'Only immutable Open WebUI references are allowed.' }
    $digest = $Candidate.Split('@')[1]
    $detail = Invoke-V19DockerProcess @('buildx','imagetools','inspect',$Candidate) 180
    if ($detail.ExitCode -ne 0) { throw ('Immutable reference verification failed: '+(Protect-WudRegistryDiagnostic $detail.Stderr)) }
    $digestLines = @([regex]::Matches($detail.Stdout,'(?m)^Digest:\s+(sha256:[a-f0-9]{64})\s*$'))
    if ($digestLines.Count -ne 1 -or $digestLines[0].Groups[1].Value -cne $digest) { throw 'Immutable index digest mismatch.' }
    $raw = Invoke-V19DockerProcess @('buildx','imagetools','inspect','--raw',$Candidate) 180
    if ($raw.ExitCode -ne 0) { throw ('Immutable index read failed: '+(Protect-WudRegistryDiagnostic $raw.Stderr)) }
    $index = ConvertFrom-Json -InputObject $raw.Stdout -AsHashtable
    if ($index.schemaVersion -ne 2 -or $index.mediaType -notin @('application/vnd.oci.image.index.v1+json','application/vnd.docker.distribution.manifest.list.v2+json')) { throw 'Expected immutable multi-platform index.' }
    $members = @($index.manifests | Where-Object { $_.platform.os -ceq 'linux' -and $_.platform.architecture -ceq 'amd64' })
    if ($members.Count -ne 1 -or $members[0].digest -cnotmatch '^sha256:[a-f0-9]{64}$' -or $members[0].mediaType -notin @('application/vnd.oci.image.manifest.v1+json','application/vnd.docker.distribution.manifest.v2+json')) { throw 'Expected one verified Linux AMD64 platform manifest.' }
    return $members[0].digest
}
function Get-V19PullRetryDelay([string]$Diagnostic,[int]$Attempt,[bool]$IndexRevalidated) {
    if ($Attempt -ge 4) { return -1 }
    if ($Diagnostic -match '(?i)\b(?:401|403)\b|unauthori[sz]ed|denied|forbidden|authentication required|x509|certificate|invalid reference|no such host') { return -1 }
    if ($Diagnostic -match '(?i)\b404\b|manifest unknown|not found') {
        if (-not $IndexRevalidated) { return -1 }
        return @(2,5,10)[$Attempt-1]
    }
    return Get-WudRegistryRetryDecision $Diagnostic $Attempt
}
function Invoke-V19ImmutablePull([string]$Candidate) {
    $memberDigest = Assert-V19ImmutableReference $Candidate
    for ($attempt=1; $attempt -le 4; $attempt++) {
        $pull = Invoke-V19DockerProcess @('pull','--platform','linux/amd64',$Candidate) 900
        if ($pull.ExitCode -eq 0) {
            $inspect = Invoke-V19DockerProcess @('image','inspect',$Candidate) 60
            if ($inspect.ExitCode -ne 0) { throw 'Pulled immutable image cannot be inspected.' }
            $imageInfo = @(ConvertFrom-Json -InputObject $inspect.Stdout -AsHashtable)
            if ($imageInfo.Count -ne 1 -or $imageInfo[0].Os -cne 'linux' -or $imageInfo[0].Architecture -cne 'amd64' -or $Candidate -cnotin @($imageInfo[0].RepoDigests) -or $imageInfo[0].Id -cnotmatch '^sha256:[a-f0-9]{64}$') { throw 'Pulled image identity or platform mismatch.' }
            Write-Host "PASS: immutable pull and platform identity: $Candidate"
            return
        }
        $message = $pull.Stderr + "`n" + $pull.Stdout
        $confirmed = $false
        if ($attempt -lt 4 -and $message -match '(?i)\b404\b|manifest unknown|not found' -and $message -notmatch '(?i)\b(?:401|403)\b|unauthori[sz]ed|denied|forbidden|authentication required|x509|certificate|invalid reference|no such host') {
            if ((Assert-V19ImmutableReference $Candidate) -cne $memberDigest) { throw 'Immutable platform membership changed.' }
            $confirmed = $true
        }
        $delay = Get-V19PullRetryDelay $message $attempt $confirmed
        $safeMessage = Protect-WudRegistryDiagnostic $message
        if ($delay -lt 0) { throw "Immutable pull failed after $attempt attempt(s): $safeMessage" }
        Write-Warning "Immutable pull attempt $attempt failed: $safeMessage. Retrying in $delay seconds."
        Start-Sleep -Seconds $delay
        if ((Assert-V19ImmutableReference $Candidate) -cne $memberDigest) { throw 'Immutable platform membership changed.' }
    }
    throw 'Immutable pull exhausted.'
}
