#requires -Version 7.5
# WUD SQLite Backup Retention Candidate V1.2. Preserves ISO-8601 offsets and fail-closed retention gates.
[CmdletBinding()]
param(
    [ValidateSet('Plan','Apply','FixtureTest')]
    [string]$Mode = 'Plan'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'WUD-SQLite-Locks.ps1')

$script:Root = 'D:\Docker\Maintenance\WUD-Custom-Updates'
$script:BackupRoot = Join-Path $script:Root 'Backups'
$script:MinimumVerifiedBackups = 3
$script:RetentionDays = 30
$script:HelperDigest = 'c5ba3deef00c7758561a0f03c26f44f10589263d40e732b8748e0d1f38f6dd89'
$script:RunId = [guid]::NewGuid().ToString('N')
$script:LogPath = $null

function Write-Log {
    param([Parameter(Mandatory)][string]$Message)
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    if ($script:LogPath) {
        try { Add-Content -LiteralPath $script:LogPath -Value $line -Encoding utf8 }
        catch { Write-Warning "Could not append retention log: $($_.Exception.Message)" }
    }
}

function Get-FullPath {
    param([Parameter(Mandatory)][string]$Path)
    $full = [IO.Path]::GetFullPath($Path)
    $pathRoot = [IO.Path]::GetPathRoot($full)
    if ($full.Length -gt $pathRoot.Length) {
        $full = $full.TrimEnd([char[]]@([IO.Path]::DirectorySeparatorChar,[IO.Path]::AltDirectorySeparatorChar))
    }
    return $full
}

function Test-IsReparsePoint {
    param([Parameter(Mandatory)][string]$Path)
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    return (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)
}

function Read-JsonFile {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Required JSON file is missing: $(Split-Path -Leaf $Path)"
    }
    return (Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -DateKind String -ErrorAction Stop)
}

function ConvertTo-UtcDateTimeOffset {
    param([Parameter(Mandatory)][string]$Value, [Parameter(Mandatory)][string]$Field)
    try {
        return [DateTimeOffset]::Parse(
            $Value,
            [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::None
        ).ToUniversalTime()
    }
    catch {
        throw "Invalid $Field timestamp."
    }
}

function Test-BackupDirectory {
    param(
        [Parameter(Mandatory)][IO.DirectoryInfo]$Directory,
        [Parameter(Mandatory)][string]$BackupRoot,
        [Parameter(Mandatory)][DateTimeOffset]$NowUtc
    )

    $result = [ordered]@{
        IsVerified = $false
        Path = $Directory.FullName
        Name = $Directory.Name
        CreatedUtc = [DateTimeOffset]::MinValue
        BackupSha256 = ''
        BackupBytes = 0L
        Reason = ''
    }

    try {
        $rootFull = Get-FullPath -Path $BackupRoot
        $dirFull = Get-FullPath -Path $Directory.FullName
        if ([string]::Compare([IO.Path]::GetDirectoryName($dirFull), $rootFull, [StringComparison]::OrdinalIgnoreCase) -ne 0) {
            throw 'Backup directory is not a direct child of the approved backup root.'
        }
        if ($Directory.Name -notmatch '^WUD-SQLite-Online-Backup-\d{8}-\d{6}-\d{3}$') {
            throw 'Directory name is not an exact committed WUD SQLite backup name.'
        }
        if (Test-IsReparsePoint -Path $Directory.FullName) {
            throw 'Backup directory is a reparse point.'
        }
        $expectedEntries = @('wud.sqlite','backup-metadata.json','backup-complete.json','backup-host-verified.json')
        $actualEntries = @(Get-ChildItem -LiteralPath $Directory.FullName -Force -ErrorAction Stop)
        if ($actualEntries.Count -ne $expectedEntries.Count) {
            throw 'Backup directory contains missing or unexpected entries.'
        }
        foreach ($entry in $actualEntries) {
            if ($entry.PSIsContainer -or (($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) -or
                $expectedEntries -cnotcontains $entry.Name) {
                throw 'Backup directory contains a subdirectory, reparse point, or unexpected file.'
            }
        }

        $databasePath = Join-Path $Directory.FullName 'wud.sqlite'
        $metadataPath = Join-Path $Directory.FullName 'backup-metadata.json'
        $completePath = Join-Path $Directory.FullName 'backup-complete.json'
        $hostVerifiedPath = Join-Path $Directory.FullName 'backup-host-verified.json'

        foreach ($requiredPath in @($databasePath,$metadataPath,$completePath,$hostVerifiedPath)) {
            if (-not (Test-Path -LiteralPath $requiredPath -PathType Leaf)) {
                throw "Required verification artifact is missing: $(Split-Path -Leaf $requiredPath)"
            }
        }
        foreach ($sidecar in @('wud.sqlite-wal','wud.sqlite-shm','wud.sqlite-journal','wud.sqlite.partial','wud.sqlite.partial-wal','wud.sqlite.partial-shm','wud.sqlite.partial-journal')) {
            if (Test-Path -LiteralPath (Join-Path $Directory.FullName $sidecar)) {
                throw "Unexpected SQLite sidecar or partial file exists: $sidecar"
            }
        }

        $metadata = Read-JsonFile -Path $metadataPath
        $complete = Read-JsonFile -Path $completePath
        $hostVerified = Read-JsonFile -Path $hostVerifiedPath

        if ([int]$metadata.schema -ne 1 -or [int]$complete.schema -ne 1 -or [int]$hostVerified.schema -ne 1) {
            throw 'Unsupported backup evidence schema.'
        }
        if ([string]$complete.status -cne 'COMPLETE' -or [string]$hostVerified.status -cne 'HOST_VERIFIED') {
            throw 'Backup completion or host-verification status is not valid.'
        }
        if ([string]$metadata.backup_journal_mode -ine 'delete') {
            throw 'Backup is not a standalone DELETE-journal SQLite database.'
        }
        $integrityRows = @($metadata.integrity_check)
        $independentIntegrityRows = @($metadata.independent_reopen_integrity_check)
        if ($integrityRows.Count -ne 1 -or [string]$integrityRows[0] -cne 'ok' -or
            $independentIntegrityRows.Count -ne 1 -or [string]$independentIntegrityRows[0] -cne 'ok') {
            throw 'Recorded SQLite integrity evidence is not clean.'
        }

        $createdUtc = ConvertTo-UtcDateTimeOffset -Value ([string]$metadata.created_utc) -Field 'backup creation'
        $completeCreatedUtc = ConvertTo-UtcDateTimeOffset -Value ([string]$complete.created_utc) -Field 'completion'
        $verifiedUtc = ConvertTo-UtcDateTimeOffset -Value ([string]$hostVerified.verified_utc) -Field 'host verification'
        if ($createdUtc -gt $NowUtc.AddMinutes(5) -or $verifiedUtc -gt $NowUtc.AddMinutes(5)) {
            throw 'Backup evidence contains a future timestamp.'
        }
        if ($completeCreatedUtc -ne $createdUtc) {
            throw 'Completion marker creation timestamp does not exactly match backup metadata.'
        }
        if ($verifiedUtc -lt $createdUtc -or $verifiedUtc -gt $createdUtc.AddMinutes(5)) {
            throw 'Host verification timestamp must be between backup creation and five minutes after it.'
        }

        $databaseItem = Get-Item -LiteralPath $databasePath -Force
        if (($databaseItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw 'SQLite database file is a reparse point.'
        }
        $databaseBytes = [long]$databaseItem.Length
        $databaseHash = (Get-FileHash -LiteralPath $databasePath -Algorithm SHA256).Hash.ToLowerInvariant()
        $metadataHash = (Get-FileHash -LiteralPath $metadataPath -Algorithm SHA256).Hash.ToLowerInvariant()

        foreach ($expectedHash in @(
            [string]$metadata.backup_sha256,
            [string]$complete.backup_sha256,
            [string]$hostVerified.backup_sha256
        )) {
            if ($expectedHash.ToLowerInvariant() -cne $databaseHash) {
                throw 'SQLite database SHA256 does not match all verification records.'
            }
        }
        if ([string]$complete.metadata_sha256 -ine $metadataHash) {
            throw 'Backup metadata SHA256 does not match the completion marker.'
        }
        foreach ($expectedBytes in @(
            [long]$metadata.backup_bytes,
            [long]$complete.backup_bytes,
            [long]$hostVerified.backup_bytes
        )) {
            if ($expectedBytes -ne $databaseBytes) {
                throw 'SQLite database byte count does not match all verification records.'
            }
        }
        if ([string]$hostVerified.helper_digest -ine $script:HelperDigest) {
            throw 'Backup was not verified with the approved pinned helper image.'
        }

        $result.IsVerified = $true
        $result.CreatedUtc = $createdUtc
        $result.BackupSha256 = $databaseHash
        $result.BackupBytes = $databaseBytes
        $result.Reason = 'All completion markers, hashes, byte counts and recorded SQLite integrity evidence match.'
    }
    catch {
        $result.Reason = $_.Exception.Message
    }

    return [pscustomobject]$result
}

function Get-RetentionPlan {
    param(
        [Parameter(Mandatory)][string]$BackupRoot,
        [Parameter(Mandatory)][DateTimeOffset]$NowUtc
    )

    if (-not (Test-Path -LiteralPath $BackupRoot -PathType Container)) {
        throw "Backup root is missing: $BackupRoot"
    }
    if (Test-IsReparsePoint -Path $BackupRoot) {
        throw 'Backup root is a reparse point.'
    }

    $valid = [Collections.Generic.List[object]]::new()
    $invalid = [Collections.Generic.List[object]]::new()
    foreach ($directory in @(Get-ChildItem -LiteralPath $BackupRoot -Directory -Force -ErrorAction Stop)) {
        if ($directory.Name -notlike 'WUD-SQLite-Online-Backup-*') { continue }
        $record = Test-BackupDirectory -Directory $directory -BackupRoot $BackupRoot -NowUtc $NowUtc
        if ($record.IsVerified) { $valid.Add($record) }
        else { $invalid.Add($record) }
    }

    $statePath = Join-Path $BackupRoot 'backup-state.json'
    if (-not (Test-Path -LiteralPath $statePath -PathType Leaf)) {
        throw 'backup-state.json is missing. Refusing all retention deletions.'
    }
    $state = Read-JsonFile -Path $statePath
    if ([string]$state.status -notin @('Healthy','Attention')) {
        throw "Backup state is not in an understood state: $([string]$state.status)"
    }
    if ([string]::IsNullOrWhiteSpace([string]$state.last_backup_path) -or
        [string]::IsNullOrWhiteSpace([string]$state.last_backup_sha256)) {
        throw 'Backup state does not identify a last known-good backup. Refusing all deletions.'
    }

    $stateBackupPath = Get-FullPath -Path ([string]$state.last_backup_path)
    $rootFull = Get-FullPath -Path $BackupRoot
    if ([string]::Compare([IO.Path]::GetDirectoryName($stateBackupPath), $rootFull, [StringComparison]::OrdinalIgnoreCase) -ne 0) {
        throw 'Backup state points outside the approved backup root. Refusing all deletions.'
    }

    $allRecords = @($valid.ToArray()) + @($invalid.ToArray())
    $stateMatches = @($allRecords | Where-Object {
        [string]::Compare((Get-FullPath -Path $_.Path), $stateBackupPath, [StringComparison]::OrdinalIgnoreCase) -eq 0
    })

    Write-Log ("STATE REFERENCE: path={0}; state-sha256={1}; matching-directories={2}" -f `
        $stateBackupPath, ([string]$state.last_backup_sha256), $stateMatches.Count)

    if ($stateMatches.Count -eq 0) {
        $nearby = @($allRecords | Select-Object -ExpandProperty Path)
        if ($nearby.Count -gt 8) { $nearby = @($nearby | Select-Object -First 8) }
        throw ("backup-state.json references '$stateBackupPath', but no backup directory at that exact normalized path exists under the approved backup root. Inventory count={0}; sample paths={1}. Refusing all deletions." -f `
            $allRecords.Count, ($nearby -join ' | '))
    }
    if ($stateMatches.Count -ne 1) {
        throw "backup-state.json path matched $($stateMatches.Count) backup directories. Refusing all deletions."
    }

    $stateMatch = $stateMatches[0]
    if (-not $stateMatch.IsVerified) {
        throw ("backup-state.json references '$($stateMatch.Name)', but independent validation rejected it: $($stateMatch.Reason) Refusing all deletions.")
    }
    if ($stateMatch.BackupSha256 -ine [string]$state.last_backup_sha256) {
        throw ("backup-state.json SHA256 does not match the independently verified backup '$($stateMatch.Name)'. state={0}; verified={1}. Refusing all deletions." -f `
            ([string]$state.last_backup_sha256), $stateMatch.BackupSha256)
    }
    $stateBackup = $stateMatch

    $sorted = @($valid | Sort-Object -Property @{Expression={ $_.CreatedUtc.UtcDateTime.Ticks }; Descending=$true}, @{Expression={ $_.Name }; Descending=$true})
    $newestPaths = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    for ($i = 0; $i -lt [Math]::Min($script:MinimumVerifiedBackups, $sorted.Count); $i++) {
        [void]$newestPaths.Add((Get-FullPath -Path $sorted[$i].Path))
    }

    $cutoff = $NowUtc.AddDays(-$script:RetentionDays)
    $eligible = [Collections.Generic.List[object]]::new()
    if ($valid.Count -gt $script:MinimumVerifiedBackups) {
        foreach ($record in $sorted) {
            $full = Get-FullPath -Path $record.Path
            if ($record.CreatedUtc -lt $cutoff -and
                -not $newestPaths.Contains($full) -and
                [string]::Compare($full, $stateBackupPath, [StringComparison]::OrdinalIgnoreCase) -ne 0) {
                $eligible.Add($record)
            }
        }
    }

    return [pscustomobject]@{
        BackupRoot = $rootFull
        NowUtc = $NowUtc
        CutoffUtc = $cutoff
        VerifiedCount = $valid.Count
        InvalidCount = $invalid.Count
        Verified = @($sorted)
        Invalid = @($invalid)
        NewestKept = @($sorted | Select-Object -First $script:MinimumVerifiedBackups)
        StateProtectedPath = $stateBackup.Path
        DeleteCandidates = @($eligible)
    }
}

function Invoke-RetentionPlan {
    param(
        [Parameter(Mandatory)][string]$BackupRoot,
        [Parameter(Mandatory)][bool]$Apply
    )

    $plan = Get-RetentionPlan -BackupRoot $BackupRoot -NowUtc ([DateTimeOffset]::UtcNow)
    Write-Log "Inventory: verified=$($plan.VerifiedCount); unverified-retained=$($plan.InvalidCount); minimum=$script:MinimumVerifiedBackups; age-limit=$script:RetentionDays days."
    Write-Log "Protected backup-state target: $($plan.StateProtectedPath)"

    foreach ($invalid in $plan.Invalid) {
        Write-Log "RETAIN UNVERIFIED: $($invalid.Name) | $($invalid.Reason)"
    }
    foreach ($kept in $plan.NewestKept) {
        Write-Log "KEEP newest recovery point: $($kept.Name) | created=$($kept.CreatedUtc.ToString('o'))"
    }
    if ($plan.DeleteCandidates.Count -eq 0) {
        Write-Log 'No verified backup qualifies for deletion.'
        return $plan
    }
    foreach ($candidate in $plan.DeleteCandidates) {
        Write-Log "$(if ($Apply) {'DELETE eligible'} else {'PLAN delete'}) after final revalidation: $($candidate.Name) | created=$($candidate.CreatedUtc.ToString('o'))"
    }

    if (-not $Apply) {
        Write-Log 'PLAN ONLY: no backup directories were changed.'
        return $plan
    }

    $deleted = 0
    foreach ($candidate in $plan.DeleteCandidates) {
        $fresh = Get-RetentionPlan -BackupRoot $BackupRoot -NowUtc ([DateTimeOffset]::UtcNow)
        $stillEligible = @($fresh.DeleteCandidates | Where-Object {
            [string]::Compare((Get-FullPath -Path $_.Path), (Get-FullPath -Path $candidate.Path), [StringComparison]::OrdinalIgnoreCase) -eq 0
        })
        if ($stillEligible.Count -ne 1) {
            Write-Log "SKIP: candidate no longer qualifies after revalidation: $($candidate.Name)"
            continue
        }

        $current = Get-Item -LiteralPath $candidate.Path -Force -ErrorAction Stop
        if (($current.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Candidate became a reparse point. Stopping retention: $($candidate.Name)"
        }
        $parent = Get-FullPath -Path $current.Parent.FullName
        if ([string]::Compare($parent, (Get-FullPath -Path $BackupRoot), [StringComparison]::OrdinalIgnoreCase) -ne 0) {
            throw "Candidate escaped the approved backup root. Stopping retention: $($candidate.Name)"
        }

        Remove-Item -LiteralPath $candidate.Path -Recurse -Force -ErrorAction Stop
        if (Test-Path -LiteralPath $candidate.Path) {
            throw "Deletion did not complete: $($candidate.Name)"
        }
        $deleted++
        Write-Log "PASS: removed verified expired backup: $($candidate.Name)"
    }

    Write-Log "RETENTION PASS: deleted=$deleted; minimum verified recovery points preserved."
    return $plan
}

function Invoke-ProductionRetention {
    $locks = @()
    try {
        if (-not (Test-Path -LiteralPath $script:Root -PathType Container)) {
            throw "WUD maintenance root is missing: $script:Root"
        }
        if (Test-IsReparsePoint -Path $script:Root) { throw 'WUD maintenance root is a reparse point.' }
        if (-not (Test-Path -LiteralPath $script:BackupRoot -PathType Container)) {
            throw "WUD backup root is missing: $script:BackupRoot"
        }
        if (Test-IsReparsePoint -Path $script:BackupRoot) { throw 'WUD backup root is a reparse point.' }

        $logRoot = Join-Path $script:Root 'backup-logs'
        New-Item -ItemType Directory -Path $logRoot -Force | Out-Null
        $script:LogPath = Join-Path $logRoot ("sqlite-retention-{0}.log" -f (Get-Date -Format 'yyyyMMdd-HHmmss-fff'))
        Write-Log "START: WUD SQLite backup retention mode=$Mode."
        Write-Log 'No WUD container, database, Docker volume, Compose file, or existing recovery-retention task will be changed.'
        Write-Log 'Lock order: coordinator.lock -> managed-update.lock -> sqlite-backup.lock.'

        $locks = Enter-WudSQLiteLocks -Root $script:Root -Wait:($Mode -eq 'Apply')

        $null = Invoke-RetentionPlan -BackupRoot $script:BackupRoot -Apply ($Mode -eq 'Apply')
        if ($Mode -eq 'Plan') { Write-Log 'PLAN PASS: no production backup directories were modified.' }
    }
    finally {
        for ($i = $locks.Count - 1; $i -ge 0; $i--) {
            try { $locks[$i].Dispose() } catch {}
        }
    }
}

function New-FixtureBackup {
    param(
        [Parameter(Mandatory)][string]$BackupRoot,
        [Parameter(Mandatory)][int]$AgeDays,
        [Parameter(Mandatory)][string]$Tag,
        [switch]$CorruptDatabase
    )

    $createdUtc = [DateTimeOffset]::UtcNow.AddDays(-$AgeDays)
    $stamp = $createdUtc.ToLocalTime().ToString('yyyyMMdd-HHmmss-fff')
    $directory = Join-Path $BackupRoot "WUD-SQLite-Online-Backup-$stamp"
    if (Test-Path -LiteralPath $directory) { throw "Fixture collision: $directory" }
    New-Item -ItemType Directory -Path $directory -Force | Out-Null

    $databasePath = Join-Path $directory 'wud.sqlite'
    [IO.File]::WriteAllText($databasePath, "fixture-database-$Tag", [Text.UTF8Encoding]::new($false))
    $databaseBytes = (Get-Item -LiteralPath $databasePath).Length
    $databaseHash = (Get-FileHash -LiteralPath $databasePath -Algorithm SHA256).Hash.ToLowerInvariant()

    $metadata = @{
        schema = 1
        created_utc = $createdUtc.ToString('o')
        backup_journal_mode = 'delete'
        integrity_check = @('ok')
        independent_reopen_integrity_check = @('ok')
        backup_bytes = $databaseBytes
        backup_sha256 = $databaseHash
        tables = @('fixture')
        row_counts = @{fixture=1}
    }
    $metadataPath = Join-Path $directory 'backup-metadata.json'
    Set-Content -LiteralPath $metadataPath -Value (ConvertTo-Json -InputObject $metadata -Depth 10) -Encoding utf8
    $metadataHash = (Get-FileHash -LiteralPath $metadataPath -Algorithm SHA256).Hash.ToLowerInvariant()

    $complete = @{
        schema = 1
        status = 'COMPLETE'
        backup_sha256 = $databaseHash
        backup_bytes = $databaseBytes
        metadata_sha256 = $metadataHash
        created_utc = $createdUtc.ToString('o')
    }
    Set-Content -LiteralPath (Join-Path $directory 'backup-complete.json') -Value (ConvertTo-Json -InputObject $complete -Depth 10) -Encoding utf8

    $hostVerified = @{
        schema = 1
        status = 'HOST_VERIFIED'
        # Match production evidence: metadata/completion use +00:00 while the
        # host-verification marker uses the equivalent UTC Z suffix.
        verified_utc = $createdUtc.AddSeconds(5).UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss.fffffff'Z'",[Globalization.CultureInfo]::InvariantCulture)
        backup_sha256 = $databaseHash
        backup_bytes = $databaseBytes
        helper_image = 'python:3.12-alpine'
        helper_digest = $script:HelperDigest
        verification = 'Fixture evidence for retention policy tests'
    }
    Set-Content -LiteralPath (Join-Path $directory 'backup-host-verified.json') -Value (ConvertTo-Json -InputObject $hostVerified -Depth 10) -Encoding utf8

    if ($CorruptDatabase) {
        [IO.File]::AppendAllText($databasePath, '-tampered', [Text.UTF8Encoding]::new($false))
    }

    return [pscustomobject]@{
        Path = $directory
        Name = Split-Path -Leaf $directory
        CreatedUtc = $createdUtc
        BackupSha256 = $databaseHash
    }
}

function Set-FixtureState {
    param([Parameter(Mandatory)][string]$BackupRoot,[Parameter(Mandatory)][object]$Backup)
    $state = @{
        schema = 1
        status = 'Healthy'
        last_backup_utc = [DateTimeOffset]::UtcNow.ToString('o')
        last_backup_path = $Backup.Path
        last_backup_sha256 = $Backup.BackupSha256
        last_backup_bytes = 1
        last_failure_utc = $null
        pending_recovery_notification = $false
    }
    Set-Content -LiteralPath (Join-Path $BackupRoot 'backup-state.json') -Value (ConvertTo-Json -InputObject $state -Depth 10) -Encoding utf8
}

function Assert-Fixture {
    param([Parameter(Mandatory)][bool]$Condition,[Parameter(Mandatory)][string]$Message)
    if (-not $Condition) { throw "FIXTURE FAIL: $Message" }
    Write-Log "PASS: $Message"
}

function Invoke-FixtureTest {
    $fixtureRoot = Join-Path $env:TEMP ("WUD-SQLite-Retention-Fixture-" + $script:RunId.Substring(0,12))
    $script:LogPath = Join-Path $env:TEMP ("WUD-SQLite-Retention-Fixture-" + $script:RunId + '.log')
    New-Item -ItemType Directory -Path $fixtureRoot -Force | Out-Null
    $ownerPath = Join-Path $fixtureRoot '.fixture-owner.json'
    Set-Content -LiteralPath $ownerPath -Value (ConvertTo-Json @{run_id=$script:RunId;purpose='WUD SQLite retention disposable fixture'} -Compress) -Encoding utf8
    Write-Log 'START: isolated retention policy tests. Production WUD backup root is not referenced.'

    try {
        $caseA = Join-Path $fixtureRoot 'case-a'
        New-Item -ItemType Directory -Path $caseA -Force | Out-Null
        $a = @{}
        foreach ($age in @(90,60,45,40,10,1)) {
            $a[$age] = New-FixtureBackup -BackupRoot $caseA -AgeDays $age -Tag "a-$age"
        }

        # Regression: the real backup writes metadata/completion timestamps
        # with +00:00 and host verification with Z. Keep both as strings so
        # PowerShell cannot strip their differing DateTime Kind semantics.
        $timestampMetadata = Read-JsonFile -Path (Join-Path $a[1].Path 'backup-metadata.json')
        $timestampComplete = Read-JsonFile -Path (Join-Path $a[1].Path 'backup-complete.json')
        $timestampVerified = Read-JsonFile -Path (Join-Path $a[1].Path 'backup-host-verified.json')
        Assert-Fixture -Condition (
            $timestampMetadata.created_utc -is [string] -and
            $timestampComplete.created_utc -is [string] -and
            $timestampVerified.verified_utc -is [string] -and
            [string]$timestampMetadata.created_utc -match '\+00:00$' -and
            [string]$timestampVerified.verified_utc -match 'Z$'
        ) -Message 'ISO-8601 timestamps remain strings and preserve production +00:00/Z representations'
        $timestampCreated = ConvertTo-UtcDateTimeOffset -Value $timestampMetadata.created_utc -Field 'fixture creation'
        $timestampHostVerified = ConvertTo-UtcDateTimeOffset -Value $timestampVerified.verified_utc -Field 'fixture host verification'
        Assert-Fixture -Condition (($timestampHostVerified - $timestampCreated).TotalSeconds -eq 5) -Message 'mixed UTC timestamp forms normalize to the correct five-second verification interval'

        Set-FixtureState -BackupRoot $caseA -Backup $a[1]
        $planA = Get-RetentionPlan -BackupRoot $caseA -NowUtc ([DateTimeOffset]::UtcNow)
        Assert-Fixture -Condition ($planA.VerifiedCount -eq 6 -and $planA.DeleteCandidates.Count -eq 3) -Message 'three expired verified backups are eligible while newest three are protected'
        Invoke-RetentionPlan -BackupRoot $caseA -Apply $true | Out-Null
        Assert-Fixture -Condition ((Test-Path -LiteralPath $a[90].Path) -eq $false -and (Test-Path -LiteralPath $a[60].Path) -eq $false -and (Test-Path -LiteralPath $a[45].Path) -eq $false) -Message 'only expired verified backups outside the newest three were deleted'
        Assert-Fixture -Condition ((Test-Path -LiteralPath $a[40].Path) -and (Test-Path -LiteralPath $a[10].Path) -and (Test-Path -LiteralPath $a[1].Path)) -Message 'newest three verified recovery points remain'

        $caseB = Join-Path $fixtureRoot 'case-b'
        New-Item -ItemType Directory -Path $caseB -Force | Out-Null
        $b = @{}
        foreach ($age in @(90,60,45,10,1)) { $b[$age] = New-FixtureBackup -BackupRoot $caseB -AgeDays $age -Tag "b-$age" }
        Set-FixtureState -BackupRoot $caseB -Backup $b[90]
        $planB = Get-RetentionPlan -BackupRoot $caseB -NowUtc ([DateTimeOffset]::UtcNow)
        Assert-Fixture -Condition ($planB.DeleteCandidates.Count -eq 1 -and $planB.DeleteCandidates[0].Path -eq $b[60].Path) -Message 'backup-state referenced recovery point is protected even when older than 30 days'
        Invoke-RetentionPlan -BackupRoot $caseB -Apply $true | Out-Null
        Assert-Fixture -Condition ((Test-Path -LiteralPath $b[90].Path) -and -not (Test-Path -LiteralPath $b[60].Path)) -Message 'state-referenced backup retained and other eligible expired backup deleted'

        $caseC = Join-Path $fixtureRoot 'case-c'
        New-Item -ItemType Directory -Path $caseC -Force | Out-Null
        $c90 = New-FixtureBackup -BackupRoot $caseC -AgeDays 90 -Tag 'c-90'
        $c60 = New-FixtureBackup -BackupRoot $caseC -AgeDays 60 -Tag 'c-60'
        Set-FixtureState -BackupRoot $caseC -Backup $c60
        $planC = Get-RetentionPlan -BackupRoot $caseC -NowUtc ([DateTimeOffset]::UtcNow)
        Assert-Fixture -Condition ($planC.VerifiedCount -eq 2 -and $planC.DeleteCandidates.Count -eq 0) -Message 'fewer than three verified backups disables all deletion'
        Invoke-RetentionPlan -BackupRoot $caseC -Apply $true | Out-Null
        Assert-Fixture -Condition ((Test-Path -LiteralPath $c90.Path) -and (Test-Path -LiteralPath $c60.Path)) -Message 'both backups remain when minimum recovery count is not met'

        $caseD = Join-Path $fixtureRoot 'case-d'
        New-Item -ItemType Directory -Path $caseD -Force | Out-Null
        $d = @{}
        foreach ($age in @(90,60,45,10,1)) {
            $corrupt = $age -eq 90
            $d[$age] = New-FixtureBackup -BackupRoot $caseD -AgeDays $age -Tag "d-$age" -CorruptDatabase:$corrupt
        }
        Set-FixtureState -BackupRoot $caseD -Backup $d[1]
        $planD = Get-RetentionPlan -BackupRoot $caseD -NowUtc ([DateTimeOffset]::UtcNow)
        Assert-Fixture -Condition ($planD.InvalidCount -eq 1 -and $planD.DeleteCandidates.Count -eq 1 -and $planD.DeleteCandidates[0].Path -eq $d[60].Path) -Message 'tampered backup is classified unverified and excluded from deletion candidates'
        Invoke-RetentionPlan -BackupRoot $caseD -Apply $true | Out-Null
        Assert-Fixture -Condition ((Test-Path -LiteralPath $d[90].Path) -and -not (Test-Path -LiteralPath $d[60].Path)) -Message 'unverified backup is retained while eligible verified backup is deleted'

        $caseE = Join-Path $fixtureRoot 'case-e'
        New-Item -ItemType Directory -Path $caseE -Force | Out-Null
        $e1 = New-FixtureBackup -BackupRoot $caseE -AgeDays 90 -Tag 'e-90'
        $e2 = New-FixtureBackup -BackupRoot $caseE -AgeDays 60 -Tag 'e-60'
        Set-FixtureState -BackupRoot $caseE -Backup $e2
        $statePath = Join-Path $caseE 'backup-state.json'
        $badState = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json -AsHashtable
        $badState.last_backup_sha256 = '0000000000000000000000000000000000000000000000000000000000000000'
        Set-Content -LiteralPath $statePath -Value (ConvertTo-Json -InputObject $badState -Depth 10) -Encoding utf8
        $failedClosed = $false
        try { $null = Get-RetentionPlan -BackupRoot $caseE -NowUtc ([DateTimeOffset]::UtcNow) }
        catch { $failedClosed = $true }
        $failureMessage = ''
        try { $null = Get-RetentionPlan -BackupRoot $caseE -NowUtc ([DateTimeOffset]::UtcNow) }
        catch { $failureMessage = $_.Exception.Message }
        Assert-Fixture -Condition ($failedClosed -and $failureMessage -match 'SHA256 does not match' -and (Test-Path -LiteralPath $e1.Path) -and (Test-Path -LiteralPath $e2.Path)) -Message 'invalid backup-state hash fails closed with a specific diagnostic and no deletion'

        $caseF = Join-Path $fixtureRoot 'case-f'
        New-Item -ItemType Directory -Path $caseF -Force | Out-Null
        $f = @{}
        foreach ($age in @(90,60,45,10,1)) {
            $f[$age] = New-FixtureBackup -BackupRoot $caseF -AgeDays $age -Tag "f-$age" -CorruptDatabase:($age -eq 90)
        }
        Set-FixtureState -BackupRoot $caseF -Backup $f[90]
        $referenceFailure = ''
        try { $null = Get-RetentionPlan -BackupRoot $caseF -NowUtc ([DateTimeOffset]::UtcNow) }
        catch { $referenceFailure = $_.Exception.Message }
        Assert-Fixture -Condition ($referenceFailure -match 'independent validation rejected it' -and $referenceFailure -match 'SQLite database SHA256' -and (Test-Path -LiteralPath $f[90].Path) -and (Test-Path -LiteralPath $f[60].Path) -and (Test-Path -LiteralPath $f[45].Path) -and (Test-Path -LiteralPath $f[10].Path) -and (Test-Path -LiteralPath $f[1].Path)) -Message 'state-referenced unverified backup reports its exact validation reason and all backups remain untouched'

        Write-Log 'PASS: all isolated retention policy tests completed. Production backup files were not referenced.'
        return 0
    }
    finally {
        if (Test-Path -LiteralPath $ownerPath -PathType Leaf) {
            $owner = Get-Content -LiteralPath $ownerPath -Raw | ConvertFrom-Json -AsHashtable
            if ($owner.run_id -ceq $script:RunId -and $owner.purpose -ceq 'WUD SQLite retention disposable fixture') {
                Remove-Item -LiteralPath $fixtureRoot -Recurse -Force
                if (Test-Path -LiteralPath $fixtureRoot) { throw 'Disposable fixture root cleanup failed.' }
                Write-Log 'PASS: disposable fixture root removed and absence verified.'
            }
            else { throw 'Fixture ownership marker mismatch. Refusing fixture cleanup.' }
        }
    }
}

try {
    if ($Mode -eq 'FixtureTest') {
        $exit = Invoke-FixtureTest
        exit $exit
    }
    Invoke-ProductionRetention
    exit 0
}
catch {
    if ($_.Exception.Data['WudSQLiteLockContention']) {
        Write-Log "LOCK TIMEOUT: $($_.Exception.Message)"
        exit 75
    }
    Write-Error "WUD SQLite retention $Mode failed: $($_.Exception.Message)" -ErrorAction Continue
    exit 1
}
