#requires -Version 7.5
$ErrorActionPreference = 'Stop'
$bridge = Join-Path (Split-Path $PSScriptRoot) 'manual-bridge'
. "$PSScriptRoot\WudConflicts.ps1"

function Send-Result($id, $status, $stage, $reason) {
    $reply = "$bridge\responses\$id.wud"
    $temp = "$reply.$([guid]::NewGuid()).tmp"
    $body = @{id=$id; status=$status; stage=$stage; reasonCode=$reason} | ConvertTo-Json -Compress
    [IO.File]::WriteAllText($temp, $body)
    [IO.File]::Move($temp, $reply)
}

# The registered task starts once per minute. Wake on a request instead of polling Docker.
$timer = [Diagnostics.Stopwatch]::StartNew()
$watch = [IO.FileSystemWatcher]::new("$bridge\requests",'*.wud')
$child = $null
try {
    do {
        foreach ($file in Get-ChildItem -LiteralPath "$bridge\requests" -Filter '*.wud' -File) {
            $id = $file.BaseName
            if ($id -cnotmatch '^[a-f0-9]{32}$' -or $file.Length -gt 8192 -or $file.LinkType) { continue }
            [IO.File]::Move($file.FullName, "$bridge\claims\$id.wud")
            if ($file.LastWriteTimeUtc -le [datetime]::UtcNow.AddSeconds(-120)) {
                Send-Result $id Rejected Blocked ExpiredRequest
                continue
            }
            if ($child) {
                Send-Result $id Rejected Blocked UpdateInProgress
                continue
            }
            # A request can arrive after the launcher's original package check.
            try {
                $approval = [IO.File]::ReadAllText('C:\Program Files\HomeLab\WUD-dashboard.sha256').Trim()
                $manifest = [IO.File]::ReadAllBytes("$PSScriptRoot\PackageHashes.json")
                if ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($manifest)) -cne $approval) {
                    throw 'Package approval changed'
                }
                $pins = [Text.Encoding]::UTF8.GetString($manifest) | ConvertFrom-Json -AsHashtable
                foreach ($key in $pins.Keys) {
                    if ((Get-FileHash -LiteralPath "$PSScriptRoot\$key").Hash -cne $pins[$key]) { throw 'Package drift' }
                }
                if ((Get-FileHash -LiteralPath 'C:\Program Files\HomeLab\Workers\WUD.AutomaticUpdates.exe').Hash -cne '25439EA37929FABF34B88C400358AF74D79E39C37926C25B9F89B08BAE2672E2') { throw 'WUD update worker drift' }
                $start = [Diagnostics.ProcessStartInfo]::new('C:\Program Files\HomeLab\Workers\WUD.AutomaticUpdates.exe')
                $start.UseShellExecute = $false
                $start.CreateNoWindow = $true
                foreach ($arg in '-NoProfile','-NonInteractive','-File',"$PSScriptRoot\Invoke-WUDV19Automatic.ps1",'-DashboardId',$id,'-Apply','-ConfirmNoConcurrentMaintenance') {
                    $start.ArgumentList.Add($arg)
                }
                $child = [Diagnostics.Process]::Start($start)
                $runningId = $id
            } catch {
                Send-Result $id Rejected Blocked WorkerUnavailable
                throw
            }
        }
        if ($child -and $child.HasExited) {
            $code = $child.ExitCode
            $child.Dispose()
            $child = $null
            if ($code -eq 0) { Send-Result $runningId Healthy Dashboard Verified }
            elseif ($WudBlockCodes.ContainsKey($code)) { Send-Result $runningId Rejected Blocked $WudBlockCodes[$code] }
            else { Send-Result $runningId FailedOrUncertain Dashboard ReviewV19Report }
        }
        $ms = if ($child) { 300 } else { [Math]::Min(1500, 57000 - [int]$timer.ElapsedMilliseconds) }
        if ($ms -gt 0) { $null = $watch.WaitForChanged([IO.WatcherChangeTypes]'Created,Renamed', $ms) }
    } while ($child -or $timer.ElapsedMilliseconds -lt 57000)
} finally {
    $watch.Dispose()
    if ($child) { $child.Dispose() }
}
