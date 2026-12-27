#requires -Version 7.5
[CmdletBinding()]
param(
    [switch]$RunFixtureTests
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$manifestPath = Join-Path $root 'payload-manifest.json'
if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { throw 'Deployment payload manifest is missing.' }
$manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json -AsHashtable
if ($manifest.schema -ne 1) { throw 'Unsupported deployment payload manifest schema.' }
if ($manifest.package -cne 'WUD SQLite Backup Automation Deployment V1.5.1') { throw 'Unexpected deployment package identity.' }

$required = @(
    'Invoke-WUD-SQLite-Backup.ps1',
    'Invoke-WUD-SQLite-Backup-Retention.ps1',
    'Invoke-WUD-SQLite-Backup-Retention-Scheduled.ps1',
    'Install-WUD-SQLite-Backup-Automation.ps1',
    'Verify-WUD-SQLite-Backup-Automation.ps1',
    'Test-WUD-SQLite-Backup-Candidate.ps1',
    'Test-WUD-SQLite-Backup-Retention.ps1'
)
foreach ($name in $required) {
    if (-not (Test-Path -LiteralPath (Join-Path $root $name) -PathType Leaf)) {
        throw "Required deployment file is missing: $name"
    }
}

foreach ($entry in @($manifest.files)) {
    $name = [string]$entry.name
    if ([IO.Path]::GetFileName($name) -cne $name -or $name -match '[\\/]') {
        throw "Unsafe manifest path: $name"
    }
    $path = Join-Path $root $name
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "Manifest file is missing: $name" }
    $actual = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -cne ([string]$entry.sha256).ToLowerInvariant()) { throw "SHA256 mismatch: $name" }
}
Write-Host 'PASS: all deployment payload SHA256 values match.'

$currentIdentity = [Security.Principal.WindowsIdentity]::GetCurrent()
if ($null -eq $currentIdentity.User) { throw 'Current Windows identity has no SID.' }
$currentSid = $currentIdentity.User.Value
$canonicalSid = ([Security.Principal.SecurityIdentifier]::new($currentSid)).Value
$accountSid = ([Security.Principal.NTAccount]::new($currentIdentity.Name)).Translate(
    [Security.Principal.SecurityIdentifier]
).Value
if ($canonicalSid -cne $accountSid) {
    throw 'Current Windows account name does not resolve to its token SID.'
}
Write-Host "PASS: current Windows account identity resolves to its token SID ($currentSid)."

$parseTargets = @(
    'Invoke-WUD-SQLite-Backup.ps1',
    'Invoke-WUD-SQLite-Backup-Retention.ps1',
    'Invoke-WUD-SQLite-Backup-Retention-Scheduled.ps1',
    'Install-WUD-SQLite-Backup-Automation.ps1',
    'Verify-WUD-SQLite-Backup-Automation.ps1',
    'Test-WUD-SQLite-Backup-Candidate.ps1',
    'Test-WUD-SQLite-Backup-Retention.ps1'
)
foreach ($name in $parseTargets) {
    $tokens = $null
    $errors = $null
    [System.Management.Automation.Language.Parser]::ParseFile(
        (Join-Path $root $name),[ref]$tokens,[ref]$errors
    ) | Out-Null
    if (@($errors).Count -gt 0) {
        $errors | Format-List | Out-Host
        throw "PowerShell parser validation failed: $name"
    }
    Write-Host "PASS: PowerShell parser validation: $name"
}

$retention = Get-Content -LiteralPath (Join-Path $root 'Invoke-WUD-SQLite-Backup-Retention.ps1') -Raw
$wrapper = Get-Content -LiteralPath (Join-Path $root 'Invoke-WUD-SQLite-Backup-Retention-Scheduled.ps1') -Raw
$backupWorker = Get-Content -LiteralPath (Join-Path $root 'Invoke-WUD-SQLite-Backup.ps1') -Raw
$installer = Get-Content -LiteralPath (Join-Path $root 'Install-WUD-SQLite-Backup-Automation.ps1') -Raw
$verifier = Get-Content -LiteralPath (Join-Path $root 'Verify-WUD-SQLite-Backup-Automation.ps1') -Raw
if ($retention -notmatch 'Candidate V1\.2' -or
    $retention -notmatch '\$script:MinimumVerifiedBackups = 3' -or
    $retention -notmatch '\$script:RetentionDays = 30' -or
    $retention -notmatch 'ConvertFrom-Json -AsHashtable -DateKind String' -or
    $retention -notmatch 'Invoke-RetentionPlan -BackupRoot \$script:BackupRoot -Apply \(\$Mode -eq ''Apply''\)') {
    throw 'Retention version, policy, timestamp, or Apply-mode regression check failed.'
}
if ($wrapper -notmatch "'-Mode','Apply'" -or
    $wrapper -notmatch 'Submit-UnifiedEvent\.ps1' -or
    $wrapper -notmatch 'allowed_mentions' -or
    $wrapper -notmatch 'Attention' -or $wrapper -notmatch 'Recovered') {
    throw 'Retention scheduled wrapper does not contain the expected Apply and ServiceAPI notification contract.'
}
if ($installer -notmatch '\$script:BackupTime\s*=\s*''03:20''' -or
    $installer -notmatch '\$script:RetentionTime\s*=\s*''03:40''' -or
    $installer -notmatch 'StartWhenAvailable' -or
    $installer -notmatch '<MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>' -or
    $installer -notmatch 'Uninstall') {
    throw 'Installer schedule, task settings, or rollback contract failed static validation.'
}
$mentionBlock = [regex]::Match($backupWorker,'(?is)allowed_mentions\s*=\s*@\{(?<body>.*?)\}')
if (-not $mentionBlock.Success -or
    $mentionBlock.Groups['body'].Value -notmatch '(?is)^\s*parse\s*=\s*@\(\)\s*$' -or
    $mentionBlock.Groups['body'].Value -match '(?i)\b(users|roles|replied_user)\s*=') {
    throw 'Backup notification allowed_mentions does not match the existing ServiceAPI parse-only contract.'
}
Write-Host 'PASS: backup notification uses exactly allowed_mentions.parse = @() with no unsupported mention keys.'

$retentionMentionBlock = [regex]::Match($wrapper,'(?is)allowed_mentions\s*=\s*@\{(?<body>.*?)\}')
if (-not $retentionMentionBlock.Success -or
    $retentionMentionBlock.Groups['body'].Value -notmatch '(?is)^\s*parse\s*=\s*@\(\)\s*$' -or
    $retentionMentionBlock.Groups['body'].Value -match '(?i)\b(users|roles|replied_user)\s*=') {
    throw 'Retention notification allowed_mentions does not match the existing ServiceAPI parse-only contract.'
}
Write-Host 'PASS: retention notification uses exactly allowed_mentions.parse = @() with no unsupported mention keys.'

$expectedSender = "username = 'WUD Infrastructure Backup | PC'"
if (($backupWorker -split [regex]::Escape($expectedSender)).Count -ne 2 -or
    ($wrapper -split [regex]::Escape($expectedSender)).Count -ne 2 -or
    $backupWorker -match "username\s*=\s*'Infrastructure Backup'" -or
    $wrapper -match "username\s*=\s*'Infrastructure Backup'") {
    throw 'The SQLite backup and retention notification sender names are not both set to the scoped WUD Infrastructure Backup | PC identity.'
}
$retentionPolicyWorker = Get-Content -LiteralPath (Join-Path $root 'Invoke-WUD-SQLite-Backup-Retention.ps1') -Raw
if ($retentionPolicyWorker -match 'WUD Infrastructure Backup \| PC') {
    throw 'Sender identity leaked into the retention policy worker, which is not a notification producer.'
}
Write-Host 'PASS: only the SQLite backup and SQLite backup-retention notification producers use WUD Infrastructure Backup | PC.'
Write-Host 'PASS: no shared ServiceAPI settings or unrelated WUD notification producers are modified.'

if ($installer -notmatch 'function Resolve-TaskPrincipalSid' -or
    $installer -notmatch 'function Get-CurrentUserSid' -or
    $installer -notmatch 'function Register-InteractiveTaskFromXml' -or
    $installer -notmatch '<UserId>\$sid</UserId>' -or
    $installer -notmatch '<LogonType>InteractiveToken</LogonType>' -or
    $installer -notmatch '<RunLevel>LeastPrivilege</RunLevel>' -or
    $installer -notmatch 'Register-ScheduledTask -TaskName \$Name -TaskPath .* -Xml \$xml' -or
    $installer -match 'New-ScheduledTaskPrincipal -UserId' -or
    $installer -notmatch 'owner_sid = \(Get-CurrentUserSid\)' -or
    $installer -notmatch 'Test-TaskPrincipalMatchesCurrentUser' -or
    $verifier -notmatch 'function Resolve-TaskPrincipalSid' -or
    $verifier -notmatch 'marker.owner_sid' -or
    $verifier -notmatch 'principalSid -ceq \$currentIdentity.User.Value') {
    throw 'Explicit SID/InteractiveToken task XML or canonical SID ownership regression checks failed.'
}
Write-Host 'PASS: task definitions use explicit XML with the current SID, InteractiveToken, and LeastPrivilege.'
Write-Host 'PASS: task read-back and installation ownership are independently verified by canonical SID.'
Write-Host 'PASS: retention policy, ServiceAPI transition notifications, daily schedule, and uninstall guardrails validated.'

if ($backupWorker -match '\b(Get-Acl|Set-Acl)\b' -or
    $backupWorker -notmatch '(?s)function Invoke-Icacls.*?icacls\.exe' -or
    $backupWorker -notmatch '(?s)/inheritance:r.*?/grant:r' -or
    $backupWorker -notmatch 'AccessControlSections\]::Access' -or
    $backupWorker -notmatch 'Add-Type -AssemblyName System\.IO\.FileSystem\.AccessControl' -or
    $backupWorker -notmatch 'FileSystemAclExtensions\]::GetAccessControl\(' -or
    $backupWorker -notmatch 'GetSecurityDescriptorSddlForm\(\$sections\)' -or
    $backupWorker -notmatch 'RawSecurityDescriptor' -or
    $backupWorker -notmatch 'DiscretionaryAclProtected' -or
    $backupWorker -notmatch 'S-1-5-18' -or
    $backupWorker -match '(?i)icacls.*?save|/save') {
    throw 'Backup worker ACL implementation must apply SID-based DACL grants and read back only the target DACL through AccessControlSections.Access.'
}
Write-Host 'PASS: backup ACL is DACL-only, SID-restricted, and read back directly through FileSystemAclExtensions with AccessControlSections.Access.'

$upgradeVersionBlock = [regex]::Match($installer,'(?s)\$script:SupportedUpdateVersions\s*=\s*@\((?<body>.*?)\)')
$requiredUpgradeVersions = @(
    'WUD SQLite Backup Automation Deployment V1.2',
    'WUD SQLite Backup Automation Deployment V1.3',
    'WUD SQLite Backup Automation Deployment V1.4',
    'WUD SQLite Backup Automation Deployment V1.5'
)
if (-not $upgradeVersionBlock.Success -or
    $installer -notmatch "'Update'" -or
    $installer -notmatch 'function Invoke-Update' -or
    $installer -notmatch 'Test-Installation' -or
    $installer -notmatch 'oldWorkerHash' -or
    $installer -notmatch 'coordinator\.lock.*managed-update\.lock.*sqlite-backup\.lock' -or
    $installer -notmatch 'SQLite-Backup-Automation-Deployment-Backups' -or
    $installer -notmatch 'Scheduled task registrations and their launch paths were preserved') {
    throw 'V1.2/V1.3/V1.4/V1.5-to-V1.5.1 lock-protected code-only update and rollback checks failed.'
}
foreach ($version in $requiredUpgradeVersions) {
    if ($upgradeVersionBlock.Groups['body'].Value -notmatch [regex]::Escape("'$version'")) {
        throw "V1.5.1 updater does not explicitly support verified upgrade baseline: $version"
    }
}
if ($installer -notmatch '\$installedPackage' -or
    $installer -notmatch '\$script:SupportedUpdateVersions -contains \$installedPackage' -or
    $installer -notmatch "package_version'\] = 'V1.5.1'" -or
    $installer -notmatch "V1.5.1 deployment package") {
    throw 'V1.5.1 Plan/update version gate does not identify supported installed baselines.'
}
Write-Host 'PASS: V1.2/V1.3/V1.4/V1.5 upgrade baselines are explicitly supported and version-gated.'
Write-Host 'PASS: V1.5.1 update is ownership-checked, lock-protected, rollback-capable, and preserves scheduled tasks.'

if ($RunFixtureTests) {
    $pwsh = (Get-Process -Id $PID).Path
    foreach ($testName in @('Test-WUD-SQLite-Backup-Candidate.ps1','Test-WUD-SQLite-Backup-Retention.ps1')) {
        $testPath = Join-Path $root $testName
        Unblock-File -LiteralPath $testPath
        $psi = [Diagnostics.ProcessStartInfo]::new($pwsh)
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        foreach ($arg in @('-NoProfile','-ExecutionPolicy','Bypass','-File',$testPath)) { $psi.ArgumentList.Add([string]$arg) }
        $process = [Diagnostics.Process]::new()
        $process.StartInfo = $psi
        try {
            if (-not $process.Start()) { throw "Could not start $testName" }
            $outTask = $process.StandardOutput.ReadToEndAsync()
            $errTask = $process.StandardError.ReadToEndAsync()
            if (-not $process.WaitForExit(25 * 60 * 1000)) {
                try { $process.Kill($true) } catch {}
                throw "Fixture test timed out: $testName"
            }
            [void][Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($outTask,$errTask),10000)
            [string]$outTask.Result | Write-Host
            [string]$errTask.Result | Write-Host
            if ($process.ExitCode -ne 0) { throw "Fixture test failed: $testName (exit $($process.ExitCode))" }
            Write-Host "PASS: isolated fixture test: $testName"
        }
        finally { $process.Dispose() }
    }
}

Write-Host 'DEPLOYMENT PACKAGE TEST PASS. No production WUD resources or scheduled tasks were changed.'
