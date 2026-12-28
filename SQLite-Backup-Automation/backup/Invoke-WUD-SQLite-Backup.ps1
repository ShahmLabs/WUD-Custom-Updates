#requires -Version 7.0
[CmdletBinding()]
param(
    [ValidateSet('Backup','FixtureTest')]
    [string]$Mode = 'Backup'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'WUD-SQLite-Locks.ps1')

$script:Root = 'D:\Docker\Maintenance\WUD-Custom-Updates'
$script:BackupRoot = Join-Path $script:Root 'Backups'
$script:LogPath = $null
$script:RunId = [guid]::NewGuid().ToString('N')
$script:HelperImage = 'python:3.12-alpine'
$script:HelperDigest = 'c5ba3deef00c7758561a0f03c26f44f10589263d40e732b8748e0d1f38f6dd89'
$script:HelperImagePinned = $script:HelperImage + '@sha256:' + $script:HelperDigest
$script:HelperTimeoutSeconds = 180
$script:WudVolume = 'wud_wud-data'
$script:WudContainer = 'wud'
$script:NotificationRoot = 'D:\Docker\Maintenance\Notification-ServiceAPI'

function Write-Log {
    param([Parameter(Mandatory)][string]$Message)
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    if ($script:LogPath) {
        try {
            Add-Content -LiteralPath $script:LogPath -Value $line -Encoding utf8
        } catch {
            Write-Warning "Could not append local log: $($_.Exception.Message)"
        }
    }
}

function Invoke-Docker {
    param(
        [Parameter(Mandatory)][string[]]$Arguments,
        [int]$TimeoutSeconds = 120,
        [switch]$AllowFailure
    )

    $dockerCommand = Get-Command docker.exe -CommandType Application -ErrorAction Stop |
        Select-Object -First 1
    $psi = [Diagnostics.ProcessStartInfo]::new($dockerCommand.Source)
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true

    foreach ($argument in $Arguments) {
        $psi.ArgumentList.Add([string]$argument)
    }

    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $psi

    try {
        if (-not $process.Start()) {
            throw 'Docker process did not start.'
        }

        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()

        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            try { $process.Kill($true) } catch {}
            throw "Docker command timed out after $TimeoutSeconds seconds."
        }

        if (-not [Threading.Tasks.Task]::WaitAll(
            [Threading.Tasks.Task[]]@($stdoutTask, $stderrTask), 10000
        )) {
            throw 'Docker output streams did not close.'
        }

        $result = [pscustomobject]@{
            ExitCode = $process.ExitCode
            Stdout   = [string]$stdoutTask.Result
            Stderr   = [string]$stderrTask.Result
        }

        if ($result.ExitCode -ne 0 -and -not $AllowFailure) {
            $detailParts = @($result.Stderr.Trim(), $result.Stdout.Trim()) | Where-Object { $_ }
            $detail = $detailParts -join ' | '
            throw "Docker command failed (exit $($result.ExitCode)): $($Arguments[0]) $detail"
        }

        return $result
    }
    finally {
        $process.Dispose()
    }
}

function Invoke-DockerJson {
    param([Parameter(Mandatory)][string[]]$Arguments)
    $result = Invoke-Docker -Arguments $Arguments
    try {
        return ConvertFrom-Json -InputObject $result.Stdout -AsHashtable -Depth 100
    }
    catch {
        throw "Docker returned invalid JSON for '$($Arguments[0])'."
    }
}

function Get-DockerContainer {
    param([Parameter(Mandatory)][string]$Name)
    $items = @(Invoke-DockerJson -Arguments @('inspect', $Name))
    if ($items.Count -ne 1) {
        throw "Expected exactly one container named $Name."
    }
    return $items[0]
}

function Wait-BackupPrerequisites {
    # Wait outside the shared update locks while Docker Desktop and WUD start.
    $deadline = [datetime]::UtcNow.AddMinutes(8)
    do {
        try {
            $null = Get-ProductionWudSnapshot
            $probe = Invoke-Docker -Arguments @('image','inspect',$script:HelperImagePinned) -AllowFailure
            if ($probe.ExitCode -ne 0) {
                Write-Log 'Restoring missing SQLite helper by immutable digest.'
                $null = Invoke-Docker -Arguments @('pull',$script:HelperImagePinned) -TimeoutSeconds 120
            }
            Get-HelperImage
            return
        } catch {
            if ([datetime]::UtcNow -ge $deadline) { throw }
            Write-Log "WAIT: backup prerequisites unavailable. $($_.Exception.Message)"
            Start-Sleep -Seconds 20
        }
    } while ($true)
}

function Get-HelperImage {
    $raw = Invoke-Docker -Arguments @(
        'image','inspect',$script:HelperImagePinned,'--format','{{json .RepoDigests}}'
    )
    $digests = @()
    if (-not [string]::IsNullOrWhiteSpace($raw.Stdout)) {
        $digests = @(ConvertFrom-Json -InputObject $raw.Stdout)
    }

    $expected = '@sha256:' + $script:HelperDigest
    $match = @($digests | Where-Object { ([string]$_).EndsWith($expected, [StringComparison]::OrdinalIgnoreCase) })
    if ($match.Count -lt 1) {
        throw "Pinned helper image digest is unavailable. Expected $expected."
    }

    Write-Log "PASS: local helper image digest verified ($script:HelperDigest)."
}


function Invoke-Icacls {
    param(
        [Parameter(Mandatory)][string[]]$Arguments,
        [int]$TimeoutSeconds = 20
    )

    $executable = Join-Path $env:WINDIR 'System32\icacls.exe'
    if (-not (Test-Path -LiteralPath $executable -PathType Leaf)) {
        throw 'Windows icacls.exe is unavailable.'
    }

    $psi = [Diagnostics.ProcessStartInfo]::new($executable)
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    foreach ($argument in $Arguments) {
        $psi.ArgumentList.Add([string]$argument)
    }

    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $psi
    try {
        if (-not $process.Start()) {
            throw 'icacls.exe did not start.'
        }
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            try { $process.Kill($true) } catch {}
            throw "icacls.exe timed out after $TimeoutSeconds seconds."
        }
        if (-not [Threading.Tasks.Task]::WaitAll(
            [Threading.Tasks.Task[]]@($stdoutTask, $stderrTask), 10000
        )) {
            throw 'icacls.exe output streams did not close.'
        }
        return [pscustomobject]@{
            ExitCode = $process.ExitCode
            Stdout = [string]$stdoutTask.Result
            Stderr = [string]$stderrTask.Result
        }
    }
    finally {
        $process.Dispose()
    }
}

function Set-RestrictedDirectoryAcl {
    param([Parameter(Mandatory)][string]$Path)

    # Request and modify only the discretionary access-control list.
    # The scheduled task must not require any system-audit privilege.
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    if ($null -eq $identity.User) {
        throw 'Current Windows identity does not expose a user SID for backup ACLs.'
    }
    $userSid = $identity.User.Value
    $systemSid = 'S-1-5-18'
    $userGrant = '*{0}:(OI)(CI)F' -f $userSid
    $systemGrant = '*{0}:(OI)(CI)F' -f $systemSid

    $applied = Invoke-Icacls -Arguments @(
        $Path, '/inheritance:r', '/grant:r', $userGrant, $systemGrant
    )
    if ($applied.ExitCode -ne 0) {
        $detail = (@($applied.Stderr.Trim(), $applied.Stdout.Trim()) | Where-Object { $_ }) -join ' | '
        throw "DACL-only icacls permission update failed for '$Path'. $detail"
    }

    # Read only the DACL through the .NET AccessControlSections.Access API.
    # This explicitly excludes Owner, Group, and SACL/Audit information.
    # This reads the named directory itself, not a child-enumeration export.
    $sections = [Security.AccessControl.AccessControlSections]::Access
    $directoryInfo = [System.IO.DirectoryInfo]::new($Path)
    Add-Type -AssemblyName System.IO.FileSystem.AccessControl -ErrorAction Stop
    $directorySecurity = [System.IO.FileSystemAclExtensions]::GetAccessControl(
        $directoryInfo, $sections
    )
    $daclSddl = $directorySecurity.GetSecurityDescriptorSddlForm($sections)
    if ([string]::IsNullOrWhiteSpace($daclSddl) -or
        -not $daclSddl.StartsWith('D:', [StringComparison]::Ordinal)) {
        throw "DACL-only read-back did not return a DACL SDDL descriptor for '$Path'."
    }

    $descriptor = [Security.AccessControl.RawSecurityDescriptor]::new($daclSddl)
    $protectedFlag = [Security.AccessControl.ControlFlags]::DiscretionaryAclProtected
    if (($descriptor.ControlFlags -band $protectedFlag) -eq 0 -or $null -eq $descriptor.DiscretionaryAcl) {
        throw "Backup directory DACL is not protected or could not be read: $Path"
    }

    $expectedMask = [int][Security.AccessControl.FileSystemRights]::FullControl
    $expectedFlags = [Security.AccessControl.AceFlags]::ContainerInherit -bor
        [Security.AccessControl.AceFlags]::ObjectInherit
    $actualSids = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)

    foreach ($ace in $descriptor.DiscretionaryAcl) {
        if ($ace -isnot [Security.AccessControl.CommonAce] -or
            $ace.AceQualifier -ne [Security.AccessControl.AceQualifier]::AccessAllowed -or
            $ace.AccessMask -ne $expectedMask -or
            $ace.AceFlags -ne $expectedFlags) {
            throw "Backup directory DACL contains an unexpected ACE: $Path"
        }
        if (-not $actualSids.Add($ace.SecurityIdentifier.Value)) {
            throw "Backup directory DACL contains a duplicate principal ACE: $Path"
        }
    }

    if ($actualSids.Count -ne 2 -or
        -not $actualSids.Contains($userSid) -or
        -not $actualSids.Contains($systemSid)) {
        throw "Backup directory DACL did not match the restricted current-user/SYSTEM policy: $Path"
    }
}

function Write-JsonAtomic {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][object]$Value
    )

    $temporary = "$Path.$($script:RunId).tmp"
    $json = ConvertTo-Json -InputObject $Value -Depth 30
    Set-Content -LiteralPath $temporary -Value $json -Encoding utf8
    Move-Item -LiteralPath $temporary -Destination $Path -Force
}

function Get-ProductionWudSnapshot {
    $container = Get-DockerContainer -Name $script:WudContainer
    if ([string]$container.Name -ne '/wud') {
        throw 'The inspected container identity is not exactly /wud.'
    }
    if ($container.State.Status -ne 'running' -or
        $container.State.Health.Status -ne 'healthy' -or
        $container.State.Paused -or
        $container.State.Restarting) {
        throw "Production WUD is not running and healthy. State=$($container.State.Status), health=$($container.State.Health.Status)"
    }

    $mounts = @($container.Mounts | Where-Object {
        $_.Type -eq 'volume' -and
        $_.Name -ceq $script:WudVolume -and
        $_.Destination -ceq '/store'
    })

    if ($mounts.Count -ne 1 -or $mounts[0].RW -ne $true) {
        throw 'Expected exactly one read-write production mount: wud_wud-data -> /store.'
    }

    $volume = @(Invoke-DockerJson -Arguments @('volume','inspect',$script:WudVolume))
    if ($volume.Count -ne 1 -or $volume[0].Name -cne $script:WudVolume) {
        throw 'The exact WUD named volume could not be verified.'
    }

    $consumerRaw = Invoke-Docker -Arguments @(
        'ps','-a','-q','--no-trunc','--filter',"volume=$($script:WudVolume)"
    )
    $consumerIds = @($consumerRaw.Stdout -split '\r?\n' | Where-Object { $_.Trim() })
    if ($consumerIds.Count -ne 1 -or $consumerIds[0] -cne $container.Id) {
        throw "WUD volume consumer inventory is not exactly the WUD container. Consumers=$($consumerIds.Count)"
    }

    return [pscustomobject]@{
        Id = [string]$container.Id
        ImageId = [string]$container.Image
        ImageReference = [string]$container.Config.Image
        Volume = $script:WudVolume
        Health = [string]$container.State.Health.Status
    }
}

function Assert-HelperContainer {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$VolumeName,
        [Parameter(Mandatory)][bool]$VolumeReadOnly,
        [Parameter(Mandatory)][string]$BindDestination,
        [Parameter(Mandatory)][bool]$BindReadOnly
    )

    $helper = Get-DockerContainer -Name $Name
    $hostConfig = $helper.HostConfig

    if ($helper.Config.Labels['com.shahm.wud-backup.helper'] -cne 'true' -or
        $helper.Config.Labels['com.shahm.wud-backup.run'] -cne $script:RunId) {
        throw 'Temporary helper ownership labels do not match this run.'
    }
    if ($helper.Config.Image -cne $script:HelperImagePinned) {
        throw 'Temporary helper was not created from the exact pinned image digest reference.'
    }
    if ($hostConfig.NetworkMode -cne 'none' -or
        $hostConfig.ReadonlyRootfs -ne $true -or
        $hostConfig.Memory -ne 134217728 -or
        $hostConfig.PidsLimit -ne 32 -or
        @($hostConfig.CapDrop) -notcontains 'ALL' -or
        @($hostConfig.SecurityOpt | Where-Object { $_ -match '^no-new-privileges(?::true)?$' }).Count -lt 1) {
        throw 'Temporary helper security profile differs from the approved restricted profile.'
    }

    $sourceMount = @($helper.Mounts | Where-Object {
        $_.Type -eq 'volume' -and $_.Name -ceq $VolumeName -and $_.Destination -ceq '/source'
    })
    if ($sourceMount.Count -ne 1 -or $sourceMount[0].RW -ne (-not $VolumeReadOnly)) {
        throw 'Temporary helper source volume mount does not match the required access mode.'
    }

    $bindMount = @($helper.Mounts | Where-Object {
        $_.Type -eq 'bind' -and $_.Destination -ceq $BindDestination
    })
    if ($bindMount.Count -ne 1 -or $bindMount[0].RW -ne (-not $BindReadOnly)) {
        throw "Temporary helper bind mount does not match the required access mode: $BindDestination"
    }

    Write-Log "PASS: helper security and mount permissions verified before start ($Name)."
}

function Invoke-IsolatedHelper {
    param(
        [Parameter(Mandatory)][string]$Role,
        [Parameter(Mandatory)][string]$VolumeName,
        [Parameter(Mandatory)][bool]$VolumeReadOnly,
        [Parameter(Mandatory)][string]$BindSource,
        [Parameter(Mandatory)][string]$BindDestination,
        [Parameter(Mandatory)][bool]$BindReadOnly,
        [Parameter(Mandatory)][string]$PythonCode,
        [string[]]$Environment = @(),
        [int]$TimeoutSeconds = 180,
        [switch]$KeepRunning
    )

    $name = 'wud-sqlite-' + $Role + '-' + $script:RunId.Substring(0,12)
    $output = ''
    $preserveHelper = $false

    try {
        $existingHelper = Invoke-Docker -Arguments @('inspect',$name) -AllowFailure
        if ($existingHelper.ExitCode -eq 0) {
            throw "Temporary helper name collision. Refusing to reuse: $name"
        }

        $createArgs = @(
            'create',
            '--name',$name,
            '--network','none',
            '--read-only',
            '--cap-drop','ALL',
            '--security-opt','no-new-privileges',
            '--memory','134217728',
            '--pids-limit','32',
            '--label','com.shahm.wud-backup.helper=true',
            '--label',"com.shahm.wud-backup.run=$($script:RunId)",
            '--env','PYTHONDONTWRITEBYTECODE=1'
        )

        foreach ($entry in $Environment) {
            $createArgs += @('--env',$entry)
        }

        $volumeMount = "type=volume,src=$VolumeName,dst=/source"
        if ($VolumeReadOnly) { $volumeMount += ',readonly' }
        $bindMount = "type=bind,src=$BindSource,dst=$BindDestination"
        if ($BindReadOnly) { $bindMount += ',readonly' }

        $createArgs += @('--mount',$volumeMount,'--mount',$bindMount)
        $createArgs += @($script:HelperImagePinned,'python','-c',$PythonCode)

        $createdResult = Invoke-Docker -Arguments $createArgs -TimeoutSeconds 60
        if ([string]::IsNullOrWhiteSpace($createdResult.Stdout)) {
            throw 'Docker did not return a temporary helper container ID.'
        }

        Assert-HelperContainer -Name $name -VolumeName $VolumeName `
            -VolumeReadOnly $VolumeReadOnly -BindDestination $BindDestination `
            -BindReadOnly $BindReadOnly

        if ($KeepRunning) {
            $start = Invoke-Docker -Arguments @('start',$name) -TimeoutSeconds 30 -AllowFailure
            if ($start.ExitCode -ne 0) {
                throw "Could not start persistent fixture helper: $($start.Stderr.Trim()) $($start.Stdout.Trim())"
            }

            $deadline = [datetime]::UtcNow.AddSeconds(30)
            $seedMarkerSeen = $false
            while ([datetime]::UtcNow -lt $deadline) {
                $logs = Invoke-Docker -Arguments @('logs',$name) -AllowFailure
                $output = $logs.Stdout
                if ($output -match '(?m)^FIXTURE_SEEDED=') {
                    $seedMarkerSeen = $true
                    break
                }
                $current = Get-DockerContainer -Name $name
                if (-not $current.State.Running) {
                    throw "Persistent fixture seeder exited before becoming ready. Exit=$($current.State.ExitCode). $($logs.Stderr.Trim()) $output"
                }
                Start-Sleep -Milliseconds 250
            }
            if (-not $seedMarkerSeen) {
                throw 'Persistent fixture seeder did not emit its readiness marker within 30 seconds.'
            }
            $ready = Get-DockerContainer -Name $name
            if (-not $ready.State.Running) {
                throw 'Persistent fixture seeder stopped immediately after emitting its readiness marker.'
            }
            $preserveHelper = $true
            return [pscustomobject]@{ Name = $name; Output = $output }
        }

        $start = Invoke-Docker -Arguments @('start','--attach',$name) `
            -TimeoutSeconds $TimeoutSeconds -AllowFailure
        $output = $start.Stdout

        if ($start.ExitCode -ne 0) {
            $detailParts = @($start.Stderr.Trim(), $start.Stdout.Trim()) | Where-Object { $_ }
            $detail = $detailParts -join ' | '
            throw "Isolated helper returned exit code $($start.ExitCode). $detail"
        }

        $after = Get-DockerContainer -Name $name
        if ($after.State.Running -or $after.State.ExitCode -ne 0) {
            throw "Temporary helper did not exit cleanly. Running=$($after.State.Running), exit=$($after.State.ExitCode)"
        }

        return $output
    }
    finally {
        $inspection = Invoke-Docker -Arguments @('inspect',$name) -AllowFailure
        if ($inspection.ExitCode -eq 0) {
            try {
                $record = @(ConvertFrom-Json -InputObject $inspection.Stdout -AsHashtable)[0]
                $owned = $record.Config.Labels['com.shahm.wud-backup.helper'] -ceq 'true' -and
                    $record.Config.Labels['com.shahm.wud-backup.run'] -ceq $script:RunId
                if ($owned) {
                    if (-not $preserveHelper) {
                        if ($record.State.Running) {
                            $null = Invoke-Docker -Arguments @('stop','--time','5',$name) -AllowFailure
                        }
                        $null = Invoke-Docker -Arguments @('rm','-f',$name) -AllowFailure
                        $remaining = Invoke-Docker -Arguments @('inspect',$name) -AllowFailure
                        if ($remaining.ExitCode -eq 0) {
                            throw "Temporary helper was not removed: $name"
                        }
                        Write-Log "PASS: temporary helper removed ($name)."
                    }
                }
                else {
                    Write-Warning "Refusing to remove a helper with unexpected ownership labels: $name"
                }
            }
            catch {
                if ($_.Exception.Message -like 'Temporary helper was not removed*') {
                    throw
                }
                Write-Warning "Helper cleanup inspection issue for ${name}: $($_.Exception.Message)"
            }
        }
    }
}

$script:BackupPython = @'
import hashlib, json, os, sqlite3, sys, traceback
from pathlib import Path
source = Path("/source/wud.sqlite")
stage = Path("/backup")
partial = stage / "wud.sqlite.partial"
final = stage / "wud.sqlite"
def sha256(path):
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()
def atomic_json(path, value):
    tmp = path.with_name(path.name + ".tmp")
    with tmp.open("w", encoding="utf-8") as f:
        json.dump(value, f, ensure_ascii=False, indent=2, sort_keys=True)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)
try:
    if not source.is_file():
        raise RuntimeError("Source database /source/wud.sqlite is missing")
    if final.exists() or partial.exists():
        raise RuntimeError("Backup destination already contains a database")
    source_files = {}
    for name in ("wud.sqlite", "wud.sqlite-wal", "wud.sqlite-shm"):
        p = source.parent / name
        if p.exists():
            source_files[name] = p.stat().st_size
    src = sqlite3.connect("file:/source/wud.sqlite?mode=ro", uri=True, timeout=30)
    src.execute("PRAGMA query_only=ON")
    journal_mode = src.execute("PRAGMA journal_mode").fetchone()[0]
    dst = sqlite3.connect(str(partial), timeout=30)
    src.backup(dst, pages=256, sleep=0.05)
    dst.commit()
    backup_journal_mode = dst.execute("PRAGMA journal_mode=DELETE").fetchone()[0]
    if backup_journal_mode.lower() != "delete":
        raise RuntimeError("Could not finalize the standalone backup in DELETE journal mode")
    integrity = [r[0] for r in dst.execute("PRAGMA integrity_check")]
    if integrity != ["ok"]:
        raise RuntimeError("Backup integrity check did not return exactly ok")
    tables = [r[0] for r in dst.execute(
        "SELECT name FROM sqlite_schema WHERE type='table' ORDER BY name"
    )]
    row_counts = {}
    for table in tables:
        escaped = table.replace('"', '""')
        row_counts[table] = dst.execute(f'SELECT count(*) FROM "{escaped}"').fetchone()[0]
    page_count = dst.execute("PRAGMA page_count").fetchone()[0]
    user_version = dst.execute("PRAGMA user_version").fetchone()[0]
    dst.close()
    src.close()
    check = sqlite3.connect("file:" + str(partial) + "?mode=ro", uri=True, timeout=15)
    independent_integrity = [r[0] for r in check.execute("PRAGMA integrity_check")]
    if independent_integrity != ["ok"]:
        raise RuntimeError("Independent reopen integrity check failed")
    check.close()
    os.replace(partial, final)
    backup_bytes = final.stat().st_size
    backup_hash = sha256(final)
    metadata = {
        "schema": 1,
        "created_utc": __import__("datetime").datetime.now(__import__("datetime").timezone.utc).isoformat(),
        "method": "Python sqlite3 Connection.backup API",
        "source_volume": os.environ.get("WUD_BACKUP_SOURCE_VOLUME", ""),
        "source_container_id": os.environ.get("WUD_BACKUP_SOURCE_CONTAINER_ID", ""),
        "source_image_id": os.environ.get("WUD_BACKUP_SOURCE_IMAGE_ID", ""),
        "source_database": "/source/wud.sqlite",
        "source_journal_mode": journal_mode,
        "backup_journal_mode": backup_journal_mode,
        "source_file_sizes": source_files,
        "sqlite_version": sqlite3.sqlite_version,
        "integrity_check": integrity,
        "independent_reopen_integrity_check": independent_integrity,
        "page_count": page_count,
        "user_version": user_version,
        "tables": tables,
        "row_counts": row_counts,
        "backup_bytes": backup_bytes,
        "backup_sha256": backup_hash
    }
    atomic_json(stage / "backup-metadata.json", metadata)
    metadata_hash = sha256(stage / "backup-metadata.json")
    complete = {
        "schema": 1,
        "status": "COMPLETE",
        "backup_sha256": backup_hash,
        "backup_bytes": backup_bytes,
        "metadata_sha256": metadata_hash,
        "created_utc": metadata["created_utc"]
    }
    atomic_json(stage / "backup-complete.json", complete)
    print("WUD_BACKUP_RESULT=" + json.dumps({
        "status": "COMPLETE",
        "backup_bytes": backup_bytes,
        "backup_sha256": backup_hash,
        "metadata_sha256": metadata_hash,
        "source_journal_mode": journal_mode,
        "backup_journal_mode": backup_journal_mode,
        "tables": len(tables),
        "integrity": integrity,
        "independent_integrity": independent_integrity
    }, sort_keys=True))
except Exception as exc:
    try:
        if partial.exists():
            partial.unlink()
    except OSError:
        pass
    try:
        (stage / "INCOMPLETE.txt").write_text(
            "INCOMPLETE BACKUP. Do not use for restoration.\n" + str(exc)[:1000] + "\n",
            encoding="utf-8"
        )
    except OSError:
        pass
    print("WUD_BACKUP_EXCEPTION=" + type(exc).__name__ + ": " + str(exc), file=sys.stderr)
    traceback.print_exc()
    sys.exit(1)
'@

$script:VerifyPython = @'
import hashlib, json, sqlite3, sys
from pathlib import Path
root = Path("/verify")
db = root / "wud.sqlite"
meta_path = root / "backup-metadata.json"
complete_path = root / "backup-complete.json"
def sha256(path):
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()
if not db.is_file() or not meta_path.is_file() or not complete_path.is_file():
    raise SystemExit("Required committed backup files are missing")
meta = json.loads(meta_path.read_text(encoding="utf-8"))
complete = json.loads(complete_path.read_text(encoding="utf-8"))
db_hash = sha256(db)
meta_hash = sha256(meta_path)
if complete.get("status") != "COMPLETE":
    raise SystemExit("Backup completion marker is invalid")
if db_hash != complete.get("backup_sha256") or db_hash != meta.get("backup_sha256"):
    raise SystemExit("Backup database SHA256 mismatch")
if meta_hash != complete.get("metadata_sha256"):
    raise SystemExit("Backup metadata SHA256 mismatch")
if db.stat().st_size != complete.get("backup_bytes") or db.stat().st_size != meta.get("backup_bytes"):
    raise SystemExit("Backup database byte count mismatch")
conn = sqlite3.connect("file:" + str(db) + "?mode=ro", uri=True, timeout=15)
backup_journal_mode = conn.execute("PRAGMA journal_mode").fetchone()[0]
if backup_journal_mode.lower() != "delete" or meta.get("backup_journal_mode") != "delete":
    raise SystemExit("Backup is not a standalone DELETE-journal database")
integrity = [r[0] for r in conn.execute("PRAGMA integrity_check")]
if integrity != ["ok"]:
    raise SystemExit("Independent read-only integrity check failed")
tables = [r[0] for r in conn.execute(
    "SELECT name FROM sqlite_schema WHERE type='table' ORDER BY name"
)]
counts = {}
for table in tables:
    escaped = table.replace('"', '""')
    counts[table] = conn.execute(f'SELECT count(*) FROM "{escaped}"').fetchone()[0]
conn.close()
if tables != meta.get("tables") or counts != meta.get("row_counts"):
    raise SystemExit("Independent schema or row-count comparison failed")
print("WUD_BACKUP_VERIFY=" + json.dumps({
    "status": "VERIFIED",
    "backup_bytes": db.stat().st_size,
    "backup_sha256": db_hash,
    "metadata_sha256": meta_hash,
    "integrity": integrity,
    "backup_journal_mode": backup_journal_mode,
    "tables": len(tables)
}, sort_keys=True))
'@

$script:SeedPython = @'
import json, pathlib, sqlite3, time
root = pathlib.Path("/source")
c = sqlite3.connect("/source/wud.sqlite")
mode = c.execute("PRAGMA journal_mode=WAL").fetchone()[0]
if mode.lower() != "wal":
    raise RuntimeError("Fixture database did not enter WAL mode")
c.execute("PRAGMA wal_autocheckpoint=0")
c.execute("CREATE TABLE fixture_items (id INTEGER PRIMARY KEY, value TEXT NOT NULL)")
c.executemany("INSERT INTO fixture_items(value) VALUES (?)",
              [("fixture-row-%03d" % i,) for i in range(1, 151)])
c.execute("CREATE TABLE fixture_state (name TEXT PRIMARY KEY, value TEXT NOT NULL)")
c.execute("INSERT INTO fixture_state VALUES ('fixture', 'isolated-only')")
c.commit()
wal = root / "wud.sqlite-wal"
shm = root / "wud.sqlite-shm"
if not wal.is_file() or not shm.is_file() or wal.stat().st_size <= 32 or shm.stat().st_size <= 0:
    raise RuntimeError("Live WAL/SHM sidecars were not created")
print("FIXTURE_SEEDED=" + json.dumps({
    "status": "READY",
    "journal_mode": mode,
    "wal_bytes": wal.stat().st_size,
    "shm_bytes": shm.stat().st_size,
    "rows": 150
}, sort_keys=True), flush=True)
# Keep the connection open so WAL and SHM remain present during the read-only backup.
while True:
    time.sleep(1)
'@

function Get-ResultMarker {
    param(
        [Parameter(Mandatory)][string]$Output,
        [Parameter(Mandatory)][string]$Prefix
    )
    $line = @($Output -split '\r?\n' | Where-Object { $_.StartsWith($Prefix, [StringComparison]::Ordinal) } |
        Select-Object -Last 1)
    if ($line.Count -ne 1) {
        throw "Expected helper result marker '$Prefix' was not emitted."
    }
    return ConvertFrom-Json -InputObject $line[0].Substring($Prefix.Length) -AsHashtable
}

function Invoke-BackupForVolume {
    param(
        [Parameter(Mandatory)][string]$VolumeName,
        [Parameter(Mandatory)][string]$StageDirectory,
        [string]$SourceContainerId = 'fixture',
        [string]$SourceImageId = 'fixture'
    )

    if (-not (Test-Path -LiteralPath $StageDirectory -PathType Container)) {
        New-Item -ItemType Directory -Path $StageDirectory -Force | Out-Null
    }
    Set-RestrictedDirectoryAcl -Path $StageDirectory
    $incompletePath = Join-Path $StageDirectory 'INCOMPLETE.txt'
    Set-Content -LiteralPath $incompletePath -Value 'Backup transaction in progress. Do not restore.' -Encoding utf8

    try {
        $environment = @(
            "WUD_BACKUP_SOURCE_VOLUME=$VolumeName",
            "WUD_BACKUP_SOURCE_CONTAINER_ID=$SourceContainerId",
            "WUD_BACKUP_SOURCE_IMAGE_ID=$SourceImageId"
        )

        $backupOutput = Invoke-IsolatedHelper -Role 'backup' -VolumeName $VolumeName `
            -VolumeReadOnly $true -BindSource $StageDirectory -BindDestination '/backup' `
            -BindReadOnly $false -PythonCode $script:BackupPython `
            -Environment $environment -TimeoutSeconds $script:HelperTimeoutSeconds

        $backupResult = Get-ResultMarker -Output $backupOutput -Prefix 'WUD_BACKUP_RESULT='
        if ($backupResult.status -cne 'COMPLETE' -or
            (($backupResult.integrity -join ',') -ne 'ok') -or
            (($backupResult.independent_integrity -join ',') -ne 'ok')) {
            throw 'Online backup helper did not report complete integrity verification.'
        }

        $verifyOutput = Invoke-IsolatedHelper -Role 'verify' -VolumeName $VolumeName `
            -VolumeReadOnly $true -BindSource $StageDirectory -BindDestination '/verify' `
            -BindReadOnly $true -PythonCode $script:VerifyPython `
            -TimeoutSeconds $script:HelperTimeoutSeconds

        $verifyResult = Get-ResultMarker -Output $verifyOutput -Prefix 'WUD_BACKUP_VERIFY='
        if ($verifyResult.status -cne 'VERIFIED' -or
            $verifyResult.backup_sha256 -cne $backupResult.backup_sha256) {
            throw 'Independent read-only backup verification did not match the creation result.'
        }

        $databasePath = Join-Path $StageDirectory 'wud.sqlite'
        $metadataPath = Join-Path $StageDirectory 'backup-metadata.json'
        $completePath = Join-Path $StageDirectory 'backup-complete.json'

        foreach ($path in @($databasePath,$metadataPath,$completePath)) {
            if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
                throw "Required committed backup file is missing: $(Split-Path -Leaf $path)"
            }
        }
        $sidecars = @(
            @('wud.sqlite-wal','wud.sqlite-shm','wud.sqlite.partial-wal','wud.sqlite.partial-shm') |
                Where-Object { Test-Path -LiteralPath (Join-Path $StageDirectory $_) }
        )
        if ($sidecars.Count -gt 0) {
            throw "Standalone backup unexpectedly has SQLite sidecars: $($sidecars -join ', ')"
        }

        $metadata = Get-Content -LiteralPath $metadataPath -Raw | ConvertFrom-Json -AsHashtable
        $complete = Get-Content -LiteralPath $completePath -Raw | ConvertFrom-Json -AsHashtable
        $hostHash = (Get-FileHash -LiteralPath $databasePath -Algorithm SHA256).Hash.ToLowerInvariant()
        $hostBytes = (Get-Item -LiteralPath $databasePath).Length

        if ($hostHash -cne [string]$complete.backup_sha256 -or
            $hostHash -cne [string]$metadata.backup_sha256 -or
            $hostBytes -ne [long]$complete.backup_bytes -or
            $hostBytes -ne [long]$metadata.backup_bytes) {
            throw 'Host-side backup hash or byte-count verification failed.'
        }

        $hostVerified = @{
            schema = 1
            status = 'HOST_VERIFIED'
            verified_utc = [datetime]::UtcNow.ToString('o')
            backup_sha256 = $hostHash
            backup_bytes = $hostBytes
            helper_image = $script:HelperImagePinned
            helper_digest = $script:HelperDigest
            verification = 'Independent read-only helper reopen plus host SHA256'
        }
        Write-JsonAtomic -Path (Join-Path $StageDirectory 'backup-host-verified.json') -Value $hostVerified
        Write-Log "PASS: online backup and independent read-only verification. SHA256=$hostHash; bytes=$hostBytes"
        return [pscustomobject]@{
            BackupSha256 = $hostHash
            BackupBytes = $hostBytes
            Metadata = $metadata
            HostVerified = $hostVerified
        }
    }
    catch {
        $reason = $_.Exception.Message
        try {
            Set-Content -LiteralPath $incompletePath -Value (
                "INCOMPLETE BACKUP. Do not use for restoration.`r`n$reason"
            ) -Encoding utf8
        } catch {}
        throw
    }
}

function Send-BackupNotification {
    param(
        [Parameter(Mandatory)][ValidateSet('Attention','Recovered')][string]$Kind,
        [Parameter(Mandatory)][string]$Message,
        [string]$BackupPath = '',
        [string]$TransitionId = $script:RunId
    )

    $settingsPath = Join-Path $script:NotificationRoot 'bridge-settings.json'
    $submitPath = Join-Path $script:NotificationRoot 'Submit-UnifiedEvent.ps1'
    if (-not (Test-Path -LiteralPath $settingsPath -PathType Leaf) -or
        -not (Test-Path -LiteralPath $submitPath -PathType Leaf)) {
        throw 'Existing ServiceAPI bridge settings or Submit-UnifiedEvent.ps1 is missing.'
    }

    $config = Get-Content -LiteralPath $settingsPath -Raw | ConvertFrom-Json -AsHashtable
    $targets = $config.targets
    if (-not $targets.watcher -or
        $targets.watcher -cne $targets.available -or
        $targets.watcher -cne $targets.rollback -or
        $targets.watcher -ceq $targets.kuma) {
        throw 'Dedicated WUD ServiceAPI destination validation failed.'
    }

    $title = if ($Kind -eq 'Attention') {
        'WUD SQLite Backup | Attention Required'
    } else {
        'WUD SQLite Backup | Recovered'
    }
    $color = if ($Kind -eq 'Attention') { 15548997 } else { 5763719 }

    $backupLocation = if ($BackupPath) { $BackupPath } else { 'No committed backup created' }
    $detailText = $Message.Substring(0, [Math]::Min(900, $Message.Length))
    $fields = @(
        @{ name = 'Backup location'; value = $backupLocation; inline = $false },
        @{ name = 'Details'; value = $detailText; inline = $false }
    )

    $payload = @{
        username = 'WUD Infrastructure Backup | PC'
        content = ''
        # ServiceAPI preserved-payload contract accepts exactly the parse property.
        # An empty list disables every mention type without adding unsupported keys.
        allowed_mentions = @{
            parse = @()
        }
        embeds = @(
            @{
                title = $title
                description = $Message
                color = $color
                fields = $fields
                timestamp = [datetime]::UtcNow.ToString('o')
                footer = @{ text = 'PC Server | Asia/Amman' }
            }
        )
    }

    $payloadJson = ConvertTo-Json -InputObject $payload -Depth 20 -Compress
    $eventSeed = "WUD SQLite Backup`n$Kind`n$TransitionId"
    $eventHash = [Convert]::ToHexString(
        [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($eventSeed))
    ).ToLowerInvariant()

    $reply = & $submitPath -Source 'WUD SQLite Backup' -PayloadJson $payloadJson `
        -DestinationUrl ([string]$targets.watcher) -EventId $eventHash
    if ($null -eq $reply -or $reply.accepted -ne $true) {
        throw 'ServiceAPI did not acknowledge the backup notification.'
    }
    Write-Log "PASS: ServiceAPI accepted the $Kind notification (no mentions)."
}

function Read-BackupState {
    $path = Join-Path $script:BackupRoot 'backup-state.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    return (Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable)
}

function Write-BackupState {
    param([Parameter(Mandatory)][hashtable]$State)
    Write-JsonAtomic -Path (Join-Path $script:BackupRoot 'backup-state.json') -Value $State
}

function Invoke-ProductionBackup {
    $locks = @()
    $runLock = $null
    $stage = $null
    $final = $null
    $priorState = $null
    $exitCode = 0

    try {
        if (-not (Test-Path -LiteralPath $script:Root -PathType Container)) {
            throw "WUD maintenance root is missing: $script:Root"
        }
        if ((Get-Item -LiteralPath $script:Root -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'WUD maintenance root is a reparse point.'
        }

        New-Item -ItemType Directory -Path $script:BackupRoot -Force | Out-Null
        if ((Get-Item -LiteralPath $script:BackupRoot -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'WUD backup root is a reparse point.'
        }
        $logRoot = Join-Path $script:Root 'backup-logs'
        New-Item -ItemType Directory -Path $logRoot -Force | Out-Null
        $script:LogPath = Join-Path $logRoot ("sqlite-backup-{0}.log" -f (Get-Date -Format 'yyyyMMdd-HHmmss-fff'))
        $runLock = Open-WudSQLiteRunLock (Join-Path $logRoot 'sqlite-backup-run.lock')
        if (-not $runLock) {
            Write-Log 'SKIP: WUD SQLite backup is already running.'
            return
        }
        Write-Log 'START: non-disruptive WUD SQLite online backup.'
        Write-Log 'Production WUD will not be stopped, restarted, recreated, or exec-ed into.'
        Write-Log 'Lock order: coordinator.lock -> managed-update.lock -> sqlite-backup.lock.'

        Wait-BackupPrerequisites
        # Match the established lock order used by the production coordinator and recovery retention.
        $locks = Enter-WudSQLiteLocks -Root $script:Root -Wait

        $priorState = Read-BackupState
        Get-HelperImage
        $before = Get-ProductionWudSnapshot
        Write-Log "PASS: WUD healthy, exact named volume attached, sole consumer verified. Container=$($before.Id)"

        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
        $stage = Join-Path $script:BackupRoot "WUD-SQLite-Online-Backup-$stamp.partial"
        $final = Join-Path $script:BackupRoot "WUD-SQLite-Online-Backup-$stamp"
        if ((Test-Path -LiteralPath $stage) -or (Test-Path -LiteralPath $final)) {
            throw 'Unique backup destination already exists.'
        }
        New-Item -ItemType Directory -Path $stage -Force | Out-Null
        Set-RestrictedDirectoryAcl -Path $stage

        $result = Invoke-BackupForVolume -VolumeName $script:WudVolume `
            -StageDirectory $stage -SourceContainerId $before.Id -SourceImageId $before.ImageId

        $after = Get-ProductionWudSnapshot
        if ($after.Id -cne $before.Id -or
            $after.ImageId -cne $before.ImageId -or
            $after.Health -cne 'healthy' -or
            $after.Volume -cne $before.Volume) {
            throw 'Production WUD identity, image, health, or volume changed during backup.'
        }

        Move-Item -LiteralPath $stage -Destination $final
        $stage = $null
        $incompleteFinal = Join-Path $final 'INCOMPLETE.txt'
        if (Test-Path -LiteralPath $incompleteFinal) {
            Remove-Item -LiteralPath $incompleteFinal -Force -ErrorAction Stop
        }
        if (Test-Path -LiteralPath $incompleteFinal) {
            throw 'Could not clear the incomplete marker after final verification.'
        }

        $previousFailureUtc = $null
        $pendingRecovery = $false
        if ($priorState) {
            $previousFailureUtc = $priorState.last_failure_utc
            $pendingRecovery = ($priorState.pending_recovery_notification -eq $true) -or
                ($priorState.status -eq 'Attention' -and $priorState.attention_notification_accepted -eq $true)
        }
        $state = @{
            schema = 1
            status = 'Healthy'
            last_backup_utc = [datetime]::UtcNow.ToString('o')
            last_backup_path = $final
            last_backup_sha256 = $result.BackupSha256
            last_backup_bytes = $result.BackupBytes
            last_failure_utc = $previousFailureUtc
            pending_recovery_notification = $pendingRecovery
        }
        Write-BackupState -State $state

        Write-Log "PASS: production WUD identity and health unchanged."
        Write-Log "PASS: committed backup: $final"
        Write-Log "PASS: SHA256=$($result.BackupSha256); bytes=$($result.BackupBytes)"

        if ($pendingRecovery -and $previousFailureUtc) {
            try {
                Send-BackupNotification -Kind Recovered `
                    -Message 'A subsequent WUD database backup completed and passed independent verification. The previous backup alert is cleared.' `
                    -BackupPath $final -TransitionId ([string]$previousFailureUtc)
                $state.pending_recovery_notification = $false
                Write-BackupState -State $state
            } catch {
                Write-Log "WARNING: recovery notification remains pending: $($_.Exception.Message)"
            }
        }

        Write-Log 'BACKUP PASS.'
    }
    catch {
        $reason = $_.Exception.Message
        $exitCode = 1
        Write-Log "ATTENTION: $reason"

        if ($_.Exception.Data['WudSQLiteLockContention']) {
            try {
                Send-BackupNotification -Kind Attention -Message (
                    'The scheduled WUD SQLite backup was deferred. ' + $reason
                ) -TransitionId ([datetime]::UtcNow.ToString('o'))
            } catch {
                Write-Log "WARNING: ServiceAPI notification failed: $($_.Exception.Message)"
            }
            exit 1
        }

        if ($stage -and (Test-Path -LiteralPath $stage -PathType Container)) {
            try {
                Set-Content -LiteralPath (Join-Path $stage 'INCOMPLETE.txt') `
                    -Value "INCOMPLETE BACKUP. Do not use for restoration.`r`n$reason" -Encoding utf8
            } catch {}
        }

        $previousBackupPath = $null
        $previousBackupHash = $null
        if ($priorState) {
            $previousBackupPath = $priorState.last_backup_path
            $previousBackupHash = $priorState.last_backup_sha256
        }

        $failureTransitionUtc = [datetime]::UtcNow.ToString('o')
        $notificationAccepted = $false
        if ($priorState -and $priorState.status -eq 'Attention') {
            if ($priorState.last_failure_utc) {
                $failureTransitionUtc = [string]$priorState.last_failure_utc
            }
            $notificationAccepted = ($priorState.attention_notification_accepted -eq $true)
        }

        $state = @{
            schema = 1
            status = 'Attention'
            last_failure_utc = $failureTransitionUtc
            last_failure = $reason.Substring(0, [Math]::Min(1500, $reason.Length))
            last_backup_path = $previousBackupPath
            last_backup_sha256 = $previousBackupHash
            attention_notification_accepted = $notificationAccepted
            pending_recovery_notification = $false
        }

        try {
            New-Item -ItemType Directory -Path $script:BackupRoot -Force | Out-Null
            Write-BackupState -State $state
        } catch {
            Write-Log "WARNING: could not persist backup state: $($_.Exception.Message)"
        }

        if (-not $notificationAccepted) {
            try {
                Send-BackupNotification -Kind Attention -Message (
                    'The scheduled WUD database backup did not complete. No backup from this run was promoted to a verified recovery point. Details: ' + $reason
                ) -TransitionId $failureTransitionUtc
                $state.attention_notification_accepted = $true
                try { Write-BackupState -State $state } catch {
                    Write-Log "WARNING: notification accepted but state acknowledgement could not be saved: $($_.Exception.Message)"
                }
            } catch {
                Write-Log "WARNING: ServiceAPI notification remains pending: $($_.Exception.Message)"
            }
        }

    }
    finally {
        for ($i = $locks.Count - 1; $i -ge 0; $i--) {
            try { $locks[$i].Dispose() } catch {}
        }
        if ($runLock) { $runLock.Dispose() }
    }

    if ($exitCode -ne 0) { exit $exitCode }
}

function New-FixtureVolume {
    param([Parameter(Mandatory)][string]$Name)

    $existing = Invoke-Docker -Arguments @('volume','inspect',$Name) -AllowFailure
    if ($existing.ExitCode -eq 0) {
        throw "Disposable fixture volume name already exists. Refusing to reuse it: $Name"
    }

    $null = Invoke-Docker -Arguments @(
        'volume','create','--label','com.shahm.wud-backup.fixture=true',$Name
    )

    $created = @(Invoke-DockerJson -Arguments @('volume','inspect',$Name))
    if ($created.Count -ne 1 -or
        $created[0].Name -cne $Name -or
        $created[0].Labels['com.shahm.wud-backup.fixture'] -cne 'true') {
        throw "Disposable fixture volume ownership could not be verified: $Name"
    }
    Write-Log "PASS: disposable fixture volume created and labelled ($Name)."
}

function Remove-FixtureSeeder {
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return }

    $inspection = Invoke-Docker -Arguments @('inspect',$Name) -AllowFailure
    if ($inspection.ExitCode -ne 0) { return }
    $records = @(ConvertFrom-Json -InputObject $inspection.Stdout -AsHashtable)
    if ($records.Count -ne 1) {
        throw "Could not uniquely inspect fixture seeder: $Name"
    }
    $record = $records[0]
    $owned = $record.Config.Labels['com.shahm.wud-backup.helper'] -ceq 'true' -and
        $record.Config.Labels['com.shahm.wud-backup.run'] -ceq $script:RunId
    if (-not $owned) {
        throw "Refusing to remove fixture seeder with unexpected ownership: $Name"
    }
    if ($record.State.Running) {
        $stop = Invoke-Docker -Arguments @('stop','--time','5',$Name) -TimeoutSeconds 20 -AllowFailure
        if ($stop.ExitCode -ne 0) {
            throw "Could not stop fixture seeder cleanly: $Name"
        }
    }
    $null = Invoke-Docker -Arguments @('rm',$Name)
    $remaining = Invoke-Docker -Arguments @('inspect',$Name) -AllowFailure
    if ($remaining.ExitCode -eq 0) {
        throw "Fixture seeder was not removed: $Name"
    }
    Write-Log "PASS: persistent fixture seeder stopped and removed ($Name)."
}

function Invoke-FixtureTest {
    $tempRoot = Join-Path $env:TEMP ("WUD-SQLite-Backup-Fixture-" + $script:RunId.Substring(0,12))
    $goodVolume = 'wud-backup-fixture-' + $script:RunId.Substring(0,10)
    $emptyVolume = 'wud-backup-empty-' + $script:RunId.Substring(0,10)
    $seedHelperName = $null
    $exitCode = 0

    try {
        $script:LogPath = Join-Path $env:TEMP ("WUD-SQLite-Backup-Fixture-" + $script:RunId + '.log')
        New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null
        Write-Log 'START: isolated Docker fixture test. Production WUD and its volume are not referenced.'
        Get-HelperImage

        New-FixtureVolume -Name $goodVolume

        $seed = Invoke-IsolatedHelper -Role 'seed' -VolumeName $goodVolume `
            -VolumeReadOnly $false -BindSource $tempRoot -BindDestination '/seed-output' `
            -BindReadOnly $true -PythonCode $script:SeedPython -TimeoutSeconds 60 -KeepRunning
        $seedHelperName = [string]$seed.Name
        $seedEvidence = Get-ResultMarker -Output ([string]$seed.Output) -Prefix 'FIXTURE_SEEDED='
        if ($seedEvidence.status -cne 'READY' -or
            $seedEvidence.journal_mode -cne 'wal' -or
            [long]$seedEvidence.wal_bytes -le 32 -or
            [long]$seedEvidence.shm_bytes -le 0 -or
            [int]$seedEvidence.rows -ne 150) {
            throw 'Persistent fixture did not retain a valid live WAL/SHM database state.'
        }
        Write-Log "PASS: live WAL-mode fixture seeded and held open. WAL=$($seedEvidence.wal_bytes) bytes; SHM=$($seedEvidence.shm_bytes) bytes."

        $goodStage = Join-Path $tempRoot 'good.partial'
        $goodFinal = Join-Path $tempRoot 'good'
        $goodResult = Invoke-BackupForVolume -VolumeName $goodVolume -StageDirectory $goodStage
        Move-Item -LiteralPath $goodStage -Destination $goodFinal
        Remove-Item -LiteralPath (Join-Path $goodFinal 'INCOMPLETE.txt') -Force -ErrorAction SilentlyContinue

        if (-not (Test-Path -LiteralPath (Join-Path $goodFinal 'backup-host-verified.json') -PathType Leaf)) {
            throw 'Fixture backup did not produce host-verification evidence.'
        }
        Write-Log "PASS: disposable online backup independently verified. SHA256=$($goodResult.BackupSha256)"

        Remove-FixtureSeeder -Name $seedHelperName
        $seedHelperName = $null

        New-FixtureVolume -Name $emptyVolume

        $emptyStage = Join-Path $tempRoot 'empty.partial'
        $expectedFailure = $false
        try {
            $null = Invoke-BackupForVolume -VolumeName $emptyVolume -StageDirectory $emptyStage
        }
        catch {
            $expectedFailure = $true
        }

        if (-not $expectedFailure -or
            -not (Test-Path -LiteralPath (Join-Path $emptyStage 'INCOMPLETE.txt') -PathType Leaf) -or
            (Test-Path -LiteralPath (Join-Path $emptyStage 'backup-complete.json') -PathType Leaf)) {
            throw 'Missing-database fault injection did not fail closed with an incomplete marker.'
        }
        Write-Log 'PASS: missing database fault injection failed closed; no completion marker was produced.'

        Write-Log 'PASS: isolated fixture backup, independent verification, and fail-closed test completed.'
    }
    catch {
        $exitCode = 1
        Write-Log "FIXTURE TEST ATTENTION: $($_.Exception.Message)"
    }
    finally {
        try {
            Remove-FixtureSeeder -Name $seedHelperName
            $seedHelperName = $null
        }
        catch {
            Write-Warning "Fixture seeder cleanup issue: $($_.Exception.Message)"
            $exitCode = 1
        }

        foreach ($volumeName in @($goodVolume,$emptyVolume)) {
            $inspection = Invoke-Docker -Arguments @('volume','inspect',$volumeName) -AllowFailure
            if ($inspection.ExitCode -eq 0) {
                try {
                    $volumeRecord = @(ConvertFrom-Json -InputObject $inspection.Stdout -AsHashtable)[0]
                    if ($volumeRecord.Name -ceq $volumeName -and
                        $volumeRecord.Labels['com.shahm.wud-backup.fixture'] -ceq 'true') {
                        $consumers = Invoke-Docker -Arguments @(
                            'ps','-a','-q','--filter',"volume=$volumeName"
                        )
                        if (-not $consumers.Stdout.Trim()) {
                            $null = Invoke-Docker -Arguments @('volume','rm',$volumeName)
                            Write-Log "PASS: disposable fixture volume removed ($volumeName)."
                        }
                        else {
                            Write-Warning "Fixture volume still has consumers and was not removed: $volumeName"
                            $exitCode = 1
                        }
                    }
                    else {
                        Write-Warning "Refusing to remove fixture volume with unexpected identity: $volumeName"
                        $exitCode = 1
                    }
                }
                catch {
                    Write-Warning "Fixture volume cleanup issue ($volumeName): $($_.Exception.Message)"
                    $exitCode = 1
                }
            }
        }

        if ($exitCode -eq 0) {
            Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $script:LogPath -Force -ErrorAction SilentlyContinue
        }
        else {
            Write-Log "Fixture evidence retained at: $tempRoot"
            Write-Log "Fixture log retained at: $script:LogPath"
        }
    }

    if ($exitCode -ne 0) { exit $exitCode }
}

if ($Mode -eq 'FixtureTest') {
    Invoke-FixtureTest
}
else {
    Invoke-ProductionBackup
}
