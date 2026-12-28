# Assemble the flat runtime expected by the installed scripts.
[CmdletBinding()]
param([string]$Destination = (Join-Path ([IO.Path]::GetTempPath()) ('WUD-Custom-Updates-' + [guid]::NewGuid())))
$ErrorActionPreference = 'Stop'
$target = New-Item -ItemType Directory -Path $Destination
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
