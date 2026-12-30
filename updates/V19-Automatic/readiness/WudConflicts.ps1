# Known services share transaction locks but do not all consume the same resources.
function Get-WudScope([string]$Target) {
    switch -CaseSensitive ($Target) {
        { $_ -cin 'open-webui','ollama','ollama-cpu' } { return 'AI' }
        { $_ -cin 'local-sonarr','local-radarr','local-prowlarr','local-lidarr','qbittorrent','seerr' } { return 'Media' }
        'nextcloud-aio-mastercontainer' { return 'Nextcloud' }
        { $_ -cin 'local-uptime-kuma','local-audiobookshelf','kavita','dashboarr-backend',
                   'local-pocketrisu','photoprism','photoprism-mariadb','rustdesk-hbbr','rustdesk-hbbs' } { return 'Independent' }
        default { return 'Shared' }
    }
}

function Test-WudConflict($Task, [string]$Scope) {
    if ($Task.State -notin 'Running','Queued') { return $false }
    $path = $Task.TaskPath
    $name = $Task.TaskName
    if ($path -eq '\HomeLab\Media\HEVC\') {
        if ($name -eq 'ConvertNextcloudMedia') { return $Scope -in 'Nextcloud','Shared' }
        if ($name -eq 'SendNotifications') { return $false }
        return $Scope -in 'Media','Shared'
    }
    if ($path -eq '\HomeLab\Applications\AWAC\') {
        if ($Scope -notin 'AI','Shared') { return $false }
        if ($name -ceq 'StartController' -and $Task.State -eq 'Running') { return $false }
        return !(Test-ReviewedMobileHost $Task)
    }
    if ($path -eq '\HomeLab\Applications\DynamicIslandStatus\' -and $name -eq 'PublishAWACStatus') {
        return $Scope -in 'AI','Shared'
    }
    if ($path -eq '\HomeLab\Docker\WUD\' -and $name -ceq 'CoordinateAutomaticUpdates' -and
        $env:WUD_V19_SCHEDULED_RUN -ceq '1' -and $Task.State -eq 'Running') { return $false }
    return $name -match 'AWAC|HEVC|WUD.*(?:Coordinator|Recovery|Backup|Retention)|Docker Shared Network Guard|VHDX|FinalMaintenance' -or
        ($path + $name) -match '^\\HomeLab\\Docker\\(WUD\\(CoordinateAutomaticUpdates|CoordinateManagedUpdates|MaintainRecoveryRetention|RecoverRegistry|MaintainDatabaseBackups|BackupDatabase)|Maintenance\\(CompactVirtualDisk|MaintainStorage)|Networking\\MaintainSharedNetwork)$'
}

# Only fixed, public reason codes cross the dashboard bridge. Full details stay in the local report.
$WudBlockCodes = @{
    31='CoordinateEncoding'; 32='CleanTorrents'; 33='ConvertNextcloudMedia'; 34='MediaMaintenance'
    35='AIWorkload'; 36='StorageMaintenance'; 37='NetworkMaintenance'; 38='WudMaintenance'
    39='IntegrityDrift'; 40='DeploymentWindow'; 41='UpdateInProgress'; 42='DeploymentBreaker'
    43='ContainerChanged'; 44='ExpiredRequest'; 45='ContainerUnhealthy'; 46='RegistryRecovery'
}
function Get-WudBlockExit([string]$Message) {
    switch -Regex ($Message) {
        '^Maintenance tasks active: .*CoordinateEncoding' { return 31 }
        '^Maintenance tasks active: .*CleanTorrents' { return 32 }
        '^Maintenance tasks active: .*ConvertNextcloudMedia' { return 33 }
        '^Maintenance tasks active: .*(Retire-|ValidateEncoding|MaintainStaging)' { return 34 }
        '^Maintenance tasks active: .*(AWAC|StartMobileHost|Release.*Memory)|^AWAC .*|^AI updates staged' { return 35 }
        '^Maintenance tasks active: .*(Storage|VirtualDisk|VHDX)' { return 36 }
        '^Maintenance tasks active: .*Network' { return 37 }
        '^Maintenance tasks active: .*RecoverRegistry' { return 46 }
        '^Maintenance tasks active:' { return 38 }
        '^Deployment integrity guard rejected|fingerprint drift|^Protected .*drift|^V15 runtime' { return 39 }
        '^Outside the guarded trial' { return 40 }
        '^Update lock busy' { return 41 }
        '^Production authorization or breaker' { return 42 }
        '^Container changed|^Dashboard target changed' { return 43 }
        '^Dashboard target unavailable|^Expired request' { return 44 }
        '^Container unhealthy' { return 45 }
        default { return 1 }
    }
}
