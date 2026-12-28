#requires -Version 7.0
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$worker = Join-Path $PSScriptRoot 'Invoke-WUD-SQLite-Backup.ps1'
if (-not (Test-Path -LiteralPath $worker -PathType Leaf)) {
    throw "Backup worker is missing: $worker"
}

$source = Get-Content -LiteralPath $worker -Raw
$tokens = $null
$errors = $null
[System.Management.Automation.Language.Parser]::ParseFile(
    $worker, [ref]$tokens, [ref]$errors
) | Out-Null

if ($errors.Count -gt 0) {
    $errors | Format-List
    throw 'Backup worker PowerShell parser validation failed.'
}
Write-Host 'PASS: backup worker PowerShell parser validation.'

$emptySidecars = @(@('wud.sqlite-wal') | Where-Object { $_ -eq 'missing' })
$oneSidecar = @(@('wud.sqlite-wal') | Where-Object { $_ -eq 'wud.sqlite-wal' })
$manySidecars = @(@('wud.sqlite-wal','wud.sqlite-shm') | Where-Object { $_ -like 'wud.sqlite-*' })
if ($emptySidecars.Count -ne 0 -or $oneSidecar.Count -ne 1 -or $manySidecars.Count -ne 2) {
    throw 'PowerShell sidecar array cardinality regression check failed.'
}
Write-Host 'PASS: zero, one, and multiple sidecar results retain array Count semantics.'

$checks = @(
    @{
        Name = 'single-result Docker inspect handling for both fixture and production volumes'
        Pattern = '(?s)\$volume\s*=\s*@\(Invoke-DockerJson.*?\$volume\[0\]\.Name.*?\$created\s*=\s*@\(Invoke-DockerJson.*?\$created\[0\]\.Name'
    },
    @{
        Name = 'interpolated variable names are safely delimited before colons'
        Pattern = '(?<![A-Za-z0-9_])\$name:'
        Negate = $true
    },
    @{
        Name = 'container creation uses the immutable image digest reference'
        Pattern = '(?s)\$createArgs\s*\+=\s*@\(\$script:HelperImagePinned'
    },
    @{
        Name = 'helper image digest is verified again after container creation'
        Pattern = '(?s)\$helper\.Config\.Image\s*-cne\s*\$script:HelperImagePinned'
    },
    @{
        Name = 'mutable image tag is not used for helper creation'
        Pattern = '(?s)\$createArgs\s*\+=\s*@\(\$script:HelperImage\s*,'
        Negate = $true
    },
    @{
        Name = 'fixture seeder preserves a live WAL and SHM state'
        Pattern = '(?s)wal\.stat\(\)\.st_size\s*<=\s*32.*?shm\.stat\(\)\.st_size\s*<=\s*0.*?while True:\s*time\.sleep\(1\)'
    },
    @{
        Name = 'fixture seeder has ownership-checked cleanup'
        Pattern = '(?s)function Remove-FixtureSeeder.*?com\.shahm\.wud-backup\.run.*?Fixture seeder was not removed'
    },
    @{
        Name = 'SQLite sidecar inventory remains an array for zero, one, or multiple matches'
        Pattern = '(?s)\$sidecars\s*=\s*@\(\s*@\(\s*''wud\.sqlite-wal''.*?\)\s*\|\s*Where-Object\s*\{.*?\}\s*\)'
    },
    @{
        Name = 'backup directory ACL applies SID-only icacls grants and reads the target DACL through FileSystemAclExtensions and AccessControlSections.Access'
        Pattern = '(?s)function Set-RestrictedDirectoryAcl.*?Invoke-Icacls.*?/inheritance:r.*?/grant:r.*?AccessControlSections\]::Access.*?Add-Type -AssemblyName System\.IO\.FileSystem\.AccessControl.*?FileSystemAclExtensions\]::GetAccessControl\(.*?\$directoryInfo,\s*\$sections.*?GetSecurityDescriptorSddlForm\(\$sections\).*?RawSecurityDescriptor.*?DiscretionaryAclProtected.*?AccessAllowed'
    },
    @{
        Name = 'backup worker contains no Get-Acl or Set-Acl calls that can request SACL privilege'
        Pattern = '\b(Get-Acl|Set-Acl)\b'
        Negate = $true
    },
    @{
        Name = 'DACL verification does not use child-enumeration ACL exports'
        Pattern = '(?i)icacls.*?save|/save'
        Negate = $true
    },
    @{
        Name = 'production and fixture backup both use read-only source mounts'
        Pattern = '(?s)function Invoke-BackupForVolume.*?-VolumeReadOnly\s+\$true'
    }
)

foreach ($check in $checks) {
    $matched = [regex]::IsMatch($source, $check.Pattern)
    if ($check.ContainsKey('Negate') -and $check['Negate']) { $matched = -not $matched }
    if (-not $matched) {
        throw "Regression check failed: $($check.Name)"
    }
    Write-Host "PASS: $($check.Name)."
}

$pwsh = (Get-Process -Id $PID).Path
& $pwsh -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $worker -Mode FixtureTest
if ($LASTEXITCODE -ne 0) {
    throw "Isolated Docker fixture test failed with exit code $LASTEXITCODE. Preserve and inspect the fixture log."
}

Write-Host 'PASS: candidate integration tests completed. No production WUD resources were changed.'
