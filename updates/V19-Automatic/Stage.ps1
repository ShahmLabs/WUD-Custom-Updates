# Assemble the flat runtime expected by the installed scripts.
[CmdletBinding()]
param([string]$Destination = (Join-Path ([IO.Path]::GetTempPath()) ('WUD-Custom-Updates-' + [guid]::NewGuid())), [switch]$PairAwac,
    [string]$AwacRoot = 'C:\Program Files\HomeLab\AWAC')
$ErrorActionPreference = 'Stop'
$target = New-Item -ItemType Directory -Path $Destination
# Build only the AWAC handoff against the currently approved local release.
# No other registry adapter, policy or machine-specific file is replaced by this build.
if ($PairAwac) {
    $live = 'D:\Docker\Maintenance\WUD-Custom-Updates\V19-Automatic'
    $approval = [IO.File]::ReadAllText('C:\Program Files\HomeLab\WUD-dashboard.sha256').Trim()
    $bytes = [IO.File]::ReadAllBytes((Join-Path $live 'PackageHashes.json'))
    if ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)) -cne $approval) {
        throw 'Installed WUD package does not match its approval.'
    }
    $pins = [Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json -AsHashtable
    $changes = @{
        'Invoke-WUDV19Automatic.ps1' = 'coordinator'
        'Assert-WUDV16Readiness.ps1' = 'readiness'
        'WudConflicts.ps1' = 'readiness'
    }
    foreach ($name in $changes.Keys) {
        if (!$pins.Contains($name)) { throw "Missing WUD dependency: $name" }
    }
    foreach ($name in @($pins.Keys)) {
        if ($name -cnotmatch '^[A-Za-z0-9_-][A-Za-z0-9_.-]*$') { throw 'Unexpected package filename.' }
        $source = Join-Path $live $name
        if ((Get-FileHash -LiteralPath $source).Hash -cne $pins[$name]) { throw "Installed file changed: $name" }
        if ($changes.ContainsKey($name)) { $source = Join-Path $PSScriptRoot $changes[$name] $name }
        if ((Get-Item -LiteralPath $source).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Linked input $name" }
        $copy = Join-Path $target.FullName $name
        [IO.File]::Copy($source,$copy)
        $hash = (Get-FileHash -LiteralPath $copy).Hash
        if (!$changes.ContainsKey($name) -and $hash -cne $pins[$name]) { throw "File changed during staging: $name" }
        $pins[$name] = $hash
    }
    . (Join-Path $target.FullName 'WudConflicts.ps1')
    $review = Get-ReviewedAwacPins
    foreach ($relative in $review.Keys) {
        $dependency = Join-Path $AwacRoot $relative
        if ((Get-FileHash -LiteralPath $dependency -ErrorAction Stop).Hash -cnotin @($review[$relative])) {
            throw "AWAC release mismatch: $relative"
        }
    }
    [IO.File]::WriteAllText((Join-Path $target.FullName 'PackageHashes.json'), ($pins | ConvertTo-Json))
    $target.FullName
    return
}
$folders = @(
    'tests'
    'evidence'
    'readiness'
    'registry'
    'adapters'
    'coordinator'
)
foreach ($folder in $folders) {
    $source = Join-Path $PSScriptRoot $folder
    foreach ($file in Get-ChildItem -LiteralPath $source -File -Force) {
        if ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Linked input $file" }
        [IO.File]::Copy($file.FullName, (Join-Path $target.FullName $file.Name))
    }
}

$target.FullName
