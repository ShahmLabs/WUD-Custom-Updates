# Assemble the flat runtime expected by the installed scripts.
[CmdletBinding()]
param([string]$Destination = (Join-Path ([IO.Path]::GetTempPath()) ('WUD-Custom-Updates-' + [guid]::NewGuid())))
$ErrorActionPreference = 'Stop'
$target = New-Item -ItemType Directory -Path $Destination
$folders = @(
    'configuration'
    'launchers'
    'build'
    'checks'
    'recovery'
    'coordinator'
)
foreach ($folder in $folders) {
    $source = Join-Path $PSScriptRoot $folder
    foreach ($file in Get-ChildItem -LiteralPath $source -File -Force) {
        if ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Linked input $file" }
        [IO.File]::Copy($file.FullName, (Join-Path $target.FullName $file.Name))
    }
}
foreach ($folder in 'BuildSources','dashboard-groups','manual-bridge') {
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot $folder) -Destination $target.FullName -Recurse
}
$null = & "$PSScriptRoot/V19-Automatic/Stage.ps1" -Destination (Join-Path $target.FullName 'V19-Automatic')
$target.FullName
