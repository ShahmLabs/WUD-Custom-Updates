# The same checks are used by the configuration repair and private trial dispatcher.
function Assert-V18LiveContract($inspect) {
    if ($inspect.Name -cne '/open-webui' -or [long]$inspect.HostConfig.Memory -ne 2147483648 -or [long]$inspect.HostConfig.MemorySwap -ne 4294967296) { throw 'Open WebUI name or mandatory RAM/swap limit mismatch.' }
    if ($inspect.Config.Labels['com.docker.compose.project'] -cne 'local-webui' -or $inspect.Config.Labels['com.docker.compose.service'] -cne 'open-webui') { throw 'Open WebUI Compose ownership mismatch.' }
    if ($inspect.HostConfig.RestartPolicy.Name -cne 'unless-stopped') { throw 'Open WebUI restart policy mismatch.' }
    $expectedLabels = @{ 'wud.trigger.dockercompose.webui.enabled'='true'; 'wud.trigger.docker.autoupdate.enabled'='true'; 'wud.trigger.docker.manual.enabled'='false' }
    foreach ($labelName in $expectedLabels.Keys) { if ($inspect.Config.Labels[$labelName] -cne $expectedLabels[$labelName]) { throw "Open WebUI trigger mismatch: $labelName" } }
    if (@($inspect.Config.Env | Where-Object { $_ -clike 'OLLAMA_BASE_URL=*' }).Count -ne 1 -or 'OLLAMA_BASE_URL=http://local-ollama:11434' -cnotin $inspect.Config.Env) { throw 'Open WebUI Ollama endpoint mismatch.' }
    $bindings = @($inspect.HostConfig.PortBindings['8080/tcp'])
    if ($inspect.HostConfig.PortBindings.Count -ne 1 -or $bindings.Count -ne 1 -or $bindings[0].HostIp -cne '127.0.0.1' -or [string]$bindings[0].HostPort -cne '3000') { throw 'Open WebUI port binding mismatch.' }
    if ($inspect.NetworkSettings.Networks.Count -ne 1 -or -not $inspect.NetworkSettings.Networks.Contains('homelab-network')) { throw 'Open WebUI shared network mismatch.' }
    foreach ($aliasName in @('local-open-webui','open-webui')) { if ($aliasName -cnotin $inspect.NetworkSettings.Networks['homelab-network'].Aliases) { throw "Open WebUI network alias missing: $aliasName" } }
    $dataMount = @($inspect.Mounts | Where-Object Destination -CEQ '/app/backend/data')
    if ($dataMount.Count -ne 1 -or $dataMount[0].Type -cne 'bind' -or -not $dataMount[0].RW -or [IO.Path]::GetFullPath([string]$dataMount[0].Source) -ine [IO.Path]::GetFullPath('D:\Docker\Volumes\open-webui')) { throw 'Open WebUI data mount mismatch.' }
    Assert-V18HealthTest $inspect.Config.Healthcheck.Test
}
function Assert-V18HealthTest($test) {
    $expected = 'curl --silent --fail http://localhost:${PORT:-8080}/health | jq -ne ''input.status == true'' || exit 1'
    if (@($test).Count -ne 2 -or $test[0] -cne 'CMD-SHELL' -or $test[1] -cne $expected) { throw 'Open WebUI health probe mismatch.' }
}
function Convert-V18MemoryBytes($value) {
    $rawValue = [string]$value
    if ($rawValue -match '^\d+$') { return [long]$rawValue }
    if ($rawValue -match '^(\d+)\s*(?:m|mb|mib)$') { return ([long]$Matches[1] * 1MB) }
    if ($rawValue -match '^(\d+)\s*(?:g|gb|gib)$') { return ([long]$Matches[1] * 1GB) }
    throw 'Unrecognized Compose memory representation.'
}
function Assert-V18ComposeContract($serviceConfig,[switch]$RequireHealth) {
    if ($serviceConfig.container_name -cne 'open-webui' -or (Convert-V18MemoryBytes $serviceConfig.mem_limit) -ne 2147483648 -or (Convert-V18MemoryBytes $serviceConfig.memswap_limit) -ne 4294967296) { throw 'Resolved Compose name or RAM/swap limit mismatch.' }
    if ($serviceConfig.restart -cne 'unless-stopped' -or $serviceConfig.environment.OLLAMA_BASE_URL -cne 'http://local-ollama:11434') { throw 'Resolved Compose restart or Ollama endpoint mismatch.' }
    $labels = $serviceConfig.labels
    $expectedLabels = @{ 'wud.trigger.dockercompose.webui.enabled'='true'; 'wud.trigger.docker.autoupdate.enabled'='true'; 'wud.trigger.docker.manual.enabled'='false' }
    foreach ($labelName in $expectedLabels.Keys) {
        if ($labels -is [System.Collections.IDictionary]) { if ($labels[$labelName] -cne $expectedLabels[$labelName]) { throw "Resolved Compose trigger mismatch: $labelName" } }
        elseif ("$labelName=$($expectedLabels[$labelName])" -cnotin $labels) { throw "Resolved Compose trigger mismatch: $labelName" }
    }
    if (@($serviceConfig.ports).Count -ne 1 -or [string]$serviceConfig.ports[0].published -cne '3000' -or [string]$serviceConfig.ports[0].target -cne '8080' -or $serviceConfig.ports[0].host_ip -cne '127.0.0.1' -or $serviceConfig.ports[0].protocol -cne 'tcp') { throw 'Resolved Compose port binding mismatch.' }
    if ($serviceConfig.networks.Count -ne 1 -or -not $serviceConfig.networks.Contains('ai-network')) { throw 'Resolved Compose network mismatch.' }
    foreach ($aliasName in @('local-open-webui','open-webui')) { if ($aliasName -cnotin $serviceConfig.networks['ai-network'].aliases) { throw "Resolved Compose alias missing: $aliasName" } }
    $dataMount = @($serviceConfig.volumes | Where-Object target -CEQ '/app/backend/data')
    if ($dataMount.Count -ne 1 -or $dataMount[0].type -cne 'bind' -or $dataMount[0]['read_only'] -eq $true -or [IO.Path]::GetFullPath([string]$dataMount[0].source) -ine [IO.Path]::GetFullPath('D:\Docker\Volumes\open-webui')) { throw 'Resolved Compose data mount mismatch.' }
    if ($RequireHealth) {
        if (-not $serviceConfig.Contains('healthcheck') -or $serviceConfig.healthcheck.Contains('disable') -and $serviceConfig.healthcheck.disable) { throw 'Explicit Compose healthcheck absent or disabled.' }
        # Compose config may re-escape a literal dollar in its serialized representation.
        $probe = @($serviceConfig.healthcheck.test)
        if ($probe.Count -ne 2) { throw 'Unexpected Compose probe shape.' }
        Assert-V18HealthTest @($probe[0],([string]$probe[1]).Replace('$${PORT:-8080}','${PORT:-8080}'))
    }
}
function Assert-V18CanonicalInputs {
    $pins = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'V19Baseline.json') -Raw | ConvertFrom-Json -AsHashtable
    $protectedInputs = @($pins.Files)+@($pins.BaselineReceipt)
    if ($pins.ContainsKey('AuxiliaryFiles')) { $protectedInputs += @($pins.AuxiliaryFiles) }
    foreach ($entry in $protectedInputs) {
        if ((Get-Item -LiteralPath $entry.Path -ErrorAction Stop).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Pinned input is a reparse point.' }
        if ((Get-FileHash -LiteralPath $entry.Path -Algorithm SHA256).Hash -cne $entry.SHA256) { throw "Protected Open WebUI input changed: $($entry.Path)" }
    }
    $maintenanceRoot = 'D:\Docker\Maintenance\WUD-Custom-Updates'
    $map = @(Get-Content -LiteralPath 'D:\Docker\Maintenance\Canonical-Docker-Deploy\deployment-map.json' -Raw | ConvertFrom-Json -AsHashtable)
    $matches = @($map | Where-Object Project -CEQ 'local-webui')
    if ($matches.Count -ne 1) { throw 'Expected exactly one canonical Open WebUI project.' }
    $row = $matches[0]
    if ($row.Directory -cne $pins.Directory -or @($row.Services).Count -ne 1 -or $row.Services[0] -cne 'open-webui') { throw 'Canonical project ownership drift.' }
    $files = @($row.Files)
    $prefix = @($pins.Files | ForEach-Object Path)
    if ($files.Count -lt $prefix.Count -or $files.Count -ne @($files | Sort-Object -Unique).Count) { throw 'Missing or duplicate canonical files.' }
    for ($index=0; $index -lt $prefix.Count; $index++) { if ($files[$index] -cne $prefix[$index]) { throw 'Canonical file order drift.' } }
    $previous = $pins.BaselineImage
    $previousFiles = @($prefix)
    for ($index=$prefix.Count; $index -lt $files.Count; $index++) {
        $overlayPath = [string]$files[$index]
        if ($overlayPath -cnotmatch '^D:\\Docker\\Maintenance\\WUD-Custom-Updates\\managed-receipts\\open-webui-\d{8}-\d{6}-\d{3}\\candidate\.json$') { throw 'Unreviewed canonical overlay path.' }
        $receiptDir = Split-Path -Parent $overlayPath
        foreach ($checkedPath in @($receiptDir,$overlayPath,(Join-Path $receiptDir 'receipt.json'),(Join-Path $receiptDir 'deployment-map.before.json'))) {
            if ((Get-Item -LiteralPath $checkedPath -ErrorAction Stop).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Unreviewed receipt reparse point.' }
        }
        $overlay = Get-Content -LiteralPath $overlayPath -Raw | ConvertFrom-Json -AsHashtable
        if ($overlay.Count -ne 1 -or $overlay.services.Count -ne 1 -or $overlay.services['open-webui'].Count -ne 1) { throw 'Overlay is not image-only.' }
        $candidate = [string]$overlay.services['open-webui'].image
        if ($candidate -cnotmatch '^ghcr\.io/open-webui/open-webui@sha256:[a-f0-9]{64}$') { throw 'Unexpected immutable overlay image.' }
        $receiptPath = Join-Path $receiptDir 'receipt.json'
        $receipt = Get-Content -LiteralPath $receiptPath -Raw | ConvertFrom-Json -AsHashtable
        if ($receipt.Container -cne 'open-webui' -or $receipt.Status -cne 'Healthy' -or $receipt.Previous -cne $previous -or $receipt.Candidate -cnotmatch '^sha256:[a-f0-9]{64}$') { throw 'Invalid healthy receipt lineage.' }
        $journals = @(Get-ChildItem -LiteralPath (Join-Path $maintenanceRoot 'attempt-journal') -File | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json -AsHashtable } | Where-Object Receipt -CEQ $receiptPath)
        if ($journals.Count -ne 1 -or $journals[0].Container -cne 'open-webui' -or $journals[0].CandidateImage -cne $candidate -or $journals[0].CandidateId -cne $receipt.Candidate) { throw 'Missing matching attempt journal.' }
        $before = @(Get-Content -LiteralPath (Join-Path $receiptDir 'deployment-map.before.json') -Raw | ConvertFrom-Json -AsHashtable | Where-Object Project -CEQ 'local-webui')
        if ($before.Count -ne 1 -or ($before[0].Files -join '|') -cne ($previousFiles -join '|')) { throw 'Receipt map lineage mismatch.' }
        $previous = [string]$receipt.Candidate
        $previousFiles += $overlayPath
    }
    $live = @((& docker.exe --context desktop-linux container inspect open-webui | ConvertFrom-Json -AsHashtable))
    if ($LASTEXITCODE -ne 0 -or $live.Count -ne 1 -or $live[0].Image -cne $previous -or ($live[0].Config.Labels['com.docker.compose.project.config_files'] -split ',' -join '|') -cne ($files -join '|')) { throw 'Live Open WebUI identity or Compose lineage mismatch.' }
}
