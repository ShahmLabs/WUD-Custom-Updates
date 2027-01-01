# One reviewed AWAC release for the scheduled, dashboard and deployment checks.
function Get-ReviewedAwacPins {
    @{
        'Mobile\awac-mobile-host.exe' = '54DE91C0AB6476390CCB70303FFED70AC8944BF950C9D4D3A042E0B47A5698B4'
        'Desktop\Client\bridge.py' = 'E9B6301A3A1A14122A54ED0EFDE994F4E0A8FC8E9CFD12F44850532A56FF3844'
        'Desktop\Client\win_pipe.py' = '1A25C832A67CDE85A3BDB695281FB437BEFFA108569C9FEC7978F18DE94630E7'
        'Controller\Start-AWACController.ps1' = 'F9F89B64992F71ADE19E493206DFE9C02281FB5EE5F66C361DD52C6DD2942E3B'
        'Controller\state\production_host_hlv.py' = '07711664E7414AF3BB7F60CFAF75011E87D73944669CC5E9B1ABCEBED9DC28B7'
        'Controller\state\native-residency\code-direct-27b-v1\residency_transition.py' = '5D7E7E0105B027BAB6B6E3351D91FC74BDF99FFDF38E387CD9CDC6A43B9AC692'
        'Controller\state\native-residency\code-direct-27b-v1\residency_runtime.py' = '781FDAC422EE8903FC32174905150AD73C7C0E2F36B09F4F73D6BE2E65ED03C1'
        'Controller\state\native-residency\code-direct-27b-v1\residency_requests.py' = 'CF8F62C71F6E8E4FFCD19FD459F2AA966EB78AB6B4F1340187A0290F35EDC80B'
    }
}

function Test-ReviewedMobileHost($task) {
    if ($task.TaskName -cne 'StartMobileHost' -or $task.TaskPath -cne '\HomeLab\Applications\AWAC\' -or $task.State -ne 'Running') { return $false }
    $base = 'C:\Program Files\HomeLab\AWAC'
    $exe = "$base\Mobile\awac-mobile-host.exe"
    if (@($task.Actions).Count -ne 1 -or $task.Actions[0].Execute -ine $exe -or
        $task.Actions[0].Arguments -or $task.Actions[0].WorkingDirectory -ine "$base\Mobile" -or
        $task.Settings.MultipleInstances -ne 'IgnoreNew' -or $task.Settings.ExecutionTimeLimit -ne 'PT0S') { return $false }
    $running = @(Get-Process -Name awac-mobile-host -ErrorAction SilentlyContinue)
    if ($running.Count -ne 1 -or $running[0].Path -ine $exe) { return $false }
    $controller = Get-ScheduledTask -TaskPath '\HomeLab\Applications\AWAC\' -TaskName 'StartController' -ErrorAction Stop
    if ($controller.State -ne 'Running' -or @($controller.Actions).Count -ne 1 -or
        $controller.Actions[0].Execute -ine 'C:\Program Files\HomeLab\Workers\AWAC.Supervisor.Host.exe' -or
        (Get-FileHash -LiteralPath 'C:\Program Files\HomeLab\Workers\AWAC.Supervisor.Host.exe').Hash -cne '061E365E92D52DB8A975134863785BECACC9B995495556713D6CB41E8FC06318' -or
        (Get-FileHash -LiteralPath 'C:\Program Files\HomeLab\Workers\AWAC.Supervisor.exe').Hash -cne 'CF92CA680582483F5D2F068F79287296E50D8D74B916D5D2FDFBC093962CC694' -or
        (Get-FileHash -LiteralPath 'C:\Program Files\HomeLab\Workers\AWAC.Controller.exe').Hash -cne 'B76200913FBC2EBB0CF6E6F66444A7414CBF1E5F610E7F0371F0D5AC847EDFDF' -or
        $controller.Actions[0].Arguments -cne '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\HomeLab\AWAC\Controller\Start-AWACController.ps1"') { return $false }
    $pins = Get-ReviewedAwacPins
    foreach ($name in $pins.Keys) {
        if ((Get-FileHash -LiteralPath "$base\$name" -ErrorAction Stop).Hash -cnotin @($pins[$name])) { return $false }
    }
    return $true
}

function Test-AiRelease {
    (Get-FileHash 'C:\Program Files\HomeLab\AWAC\Controller\Start-AWACController.ps1').Hash -ceq (Get-ReviewedAwacPins)['Controller\Start-AWACController.ps1']
}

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

function Test-WudConflict($Task, [string]$Scope, [string]$Target, [switch]$Upcoming) {
    if (!$Upcoming -and $Task.State -notin 'Running','Queued') { return $false }
    $path = $Task.TaskPath
    $name = $Task.TaskName
    if ($path -eq '\HomeLab\Media\HEVC\') {
        if ($name -eq 'ConvertNextcloudMedia') { return $Scope -in 'Nextcloud','Shared' }
        if ($name -eq 'SendNotifications') { return $false }
        if ($name -eq 'MaintainStaging') { return $Scope -eq 'Shared' -or $Target -eq 'local-sonarr' }
        return $Scope -in 'Media','Shared'
    }
    if ($path -eq '\HomeLab\Applications\AWAC\') {
        if ($Upcoming -or $Scope -notin 'AI','Shared' -or $name -eq 'MaintainWhisperSubsMonitoring') { return $false }
        if ($name -ceq 'StartController' -and $Task.State -eq 'Running') { return $false }
        return !(Test-ReviewedMobileHost $Task)
    }
    if ($path -eq '\HomeLab\Applications\DynamicIslandStatus\' -and $name -eq 'PublishAWACStatus') { return $false }
    if ($path -eq '\HomeLab\Docker\WUD\' -and $name -ceq 'CoordinateAutomaticUpdates' -and
        $env:WUD_V19_SCHEDULED_RUN -ceq '1' -and $Task.State -eq 'Running') { return $false }
    return (!$Upcoming -and $name -match 'AWAC|HEVC|WUD.*(?:Coordinator|Recovery|Backup|Retention)|Docker Shared Network Guard|VHDX|FinalMaintenance') -or
        ($path + $name) -match '^\\HomeLab\\Docker\\(WUD\\(CoordinateAutomaticUpdates|CoordinateManagedUpdates|MaintainRecoveryRetention|RecoverRegistry|MaintainDatabaseBackups|BackupDatabase)|Maintenance\\(CompactVirtualDisk|MaintainStorage)|Networking\\MaintainSharedNetwork)$'
}

function Get-WudConflicts([string]$Scope, [string]$Target) {
    # Match the existing 30-minute AI trial and 15-minute per-service authorization.
    $now = Get-Date
    $minutes = if ($Scope -in 'AI','Shared') { 30 } else { 15 }
    $until = $now.AddMinutes($minutes)
    foreach ($task in Get-ScheduledTask -ErrorAction Stop) {
        if (Test-WudConflict $task $Scope $Target) {
            $task.TaskName
            continue
        }
        # Only actual maintenance has a predictable start. Polling and resident
        # supervisor triggers do not reserve their entire recurrence interval.
        if ($task.State -ne 'Ready' -or !(Test-WudConflict $task $Scope $Target -Upcoming)) { continue }
        $next = (Get-ScheduledTaskInfo -InputObject $task -ErrorAction Stop).NextRunTime
        if ($next -and $next -ge $now -and $next -le $until) {
            '{0} scheduled {1:yyyy-MM-dd HH:mm:ss}' -f $task.TaskName, $next
        }
    }
}

function Assert-WudNoConflict([string]$Scope, [string]$Target) {
    $conflicts = @(Get-WudConflicts $Scope $Target)
    if (!$conflicts.Count) { return }
    $active = @($conflicts | Where-Object { $_ -notmatch ' scheduled ' })
    if ($active.Count) { throw ('Maintenance tasks active: ' + ($active -join ', ')) }
    throw ('Upcoming maintenance: ' + ($conflicts -join ', '))
}

# Only fixed, public reason codes cross the dashboard bridge. Full details stay in the local report.
$WudBlockCodes = @{
    31='CoordinateEncoding'; 32='CleanTorrents'; 33='ConvertNextcloudMedia'; 34='MediaMaintenance'
    35='AIWorkload'; 36='StorageMaintenance'; 37='NetworkMaintenance'; 38='WudMaintenance'
    39='IntegrityDrift'; 40='UpcomingMaintenance'; 41='UpdateInProgress'; 42='DeploymentBreaker'
    43='ContainerChanged'; 44='ExpiredRequest'; 45='ContainerUnhealthy'; 46='RegistryRecovery'
}
function Get-WudBlockExit([string]$Message) {
    switch -Regex ($Message) {
        '^Upcoming maintenance:' { return 40 }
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
        '^Update lock busy' { return 41 }
        '^Production authorization or breaker' { return 42 }
        '^Container changed|^Dashboard target changed' { return 43 }
        '^Dashboard target unavailable|^Expired request' { return 44 }
        '^Container unhealthy' { return 45 }
        default { return 1 }
    }
}

function Test-WhisperStandby([string]$root, [datetime]$since, [string]$Failure) {
    if ($Failure -cne 'Reconciliation incomplete; deployment withheld. No breaker or attempt reservation cleared.') { return $false }
    if (Test-Path -LiteralPath (Join-Path $root 'production-deployment-approved.json')) { return $false }
    $files = @(Get-ChildItem -LiteralPath (Join-Path $root 'reconciliation') -Filter 'report-*.json' -File |
        Where-Object LastWriteTimeUtc -ge $since)
    if ($files.Count -ne 1 -or (Get-Item -LiteralPath (Join-Path $root 'registry-status.json')).LastWriteTimeUtc -lt $since) { return $false }
    $report = Get-Content -LiteralPath $files[0].FullName -Raw | ConvertFrom-Json
    $worker = 'local-whispersubs-gpu-worker'
    $proxy = 'local-whispersubs-chunk-proxy'
    $prefix = 'Production container missing or not healthy: '
    if ($report.DeploymentAllowed -isnot [bool] -or $report.DeploymentAllowed -or $report.Issues.Count -ne 2 -or
        ($prefix + $worker) -cnotin $report.Issues -or ($prefix + $proxy) -cnotin $report.Issues) { return $false }

    $status = Get-Content -LiteralPath "$env:LOCALAPPDATA\HomeLab\Coordinator\status.json" -Raw | ConvertFrom-Json -DateKind Utc
    $age = ([datetime]::UtcNow - $status.at).TotalSeconds
    if ($age -lt 0 -or $age -gt 120 -or !($status.large -or $status.gaming)) { return $false }
    foreach ($name in $worker,$proxy) {
        $check = $status.checks."Docker/$name"
        if (!$check.Up -or $check.Detail -cnotlike 'AWAC hold: *') { return $false }
    }
    $hold = Get-Content -LiteralPath 'C:\ProgramData\HomeLab\AWAC\gaming-whispersubs-pause.json' -Raw | ConvertFrom-Json
    if (($hold.monitors -join ',') -cne '110,111') { return $false }
    $state = @(& 'C:\Program Files\Docker\Docker\resources\bin\docker.exe' --context desktop-linux inspect --format '{{.Id}} {{.State.Status}} {{.State.ExitCode}} {{.State.Health.Status}}' $worker $proxy)
    if ($LASTEXITCODE -or $state.Count -ne 2 -or $state[0] -cne "$($hold.worker) exited 0 unhealthy" -or
        $state[1] -cnotmatch '^[a-f0-9]{64} running 0 unhealthy$') { return $false }
    $reply = Invoke-WebRequest -Uri 'http://127.0.0.1:9010/health' -NoProxy -SkipHttpErrorCheck -MaximumRedirection 0 -TimeoutSec 8
    return $reply.StatusCode -eq 503 -and ($reply.Content | ConvertFrom-Json).error -ceq '[Errno -2] Name or service not known'
}

function Test-CurrentWebUI($Plan) {
    $web = @($Plan | Where-Object Container -CEQ 'open-webui')
    return $web.Count -eq 1 -and $web[0].Health -ceq 'healthy' -and
        $web[0].Status -ceq 'UpstreamUnchanged' -and !$web[0].Candidate
}
