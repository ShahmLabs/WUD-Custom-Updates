#requires -Version 7.5
$ErrorActionPreference = 'Stop'
$bridge = Join-Path (Split-Path $PSScriptRoot) 'manual-bridge'
foreach ($file in Get-ChildItem -LiteralPath "$bridge\requests" -Filter '*.wud' -File) {
    $id = $file.BaseName
    if ($id -cnotmatch '^[a-f0-9]{32}$' -or $file.Length -gt 8192 -or $file.LinkType) { continue }
    $claim = "$bridge\claims\$id.wud"
    [IO.File]::Move($file.FullName,$claim)
    $status = 'Rejected'
    try {
        if ($file.LastWriteTimeUtc -gt [datetime]::UtcNow.AddSeconds(-120)) {
            $status = 'FailedOrUncertain'
            & "$PSHOME\pwsh.exe" -NoProfile -NonInteractive -File "$PSScriptRoot\Invoke-WUDV19Automatic.ps1" -DashboardId $id -Apply -ConfirmNoConcurrentMaintenance
            if ($LASTEXITCODE -eq 0) { $status = 'Healthy' }
        }
    } finally {
        $reply = "$bridge\responses\$id.wud"
        [IO.File]::WriteAllText("$reply.tmp",(@{id=$id;status=$status;stage='Dashboard';reasonCode='ReviewV19Report'}|ConvertTo-Json -Compress))
        [IO.File]::Move("$reply.tmp",$reply)
    }
}
