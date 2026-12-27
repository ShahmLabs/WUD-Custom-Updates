#Requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$Service
)

$ErrorActionPreference = 'Stop'

if ($Service -notmatch '^(local-)?(sonarr|radarr|lidarr|prowlarr|qbittorrent|flaresolverr|seerr)$') {
    return
}

$apps = @(
    @{ Name = 'sonarr'
       Port = 8989
       Version = 'v3' }
    @{ Name = 'radarr'
       Port = 7878
       Version = 'v3' }
    @{ Name = 'lidarr'
       Port = 9435
       Version = 'v1' }
    @{ Name = 'prowlarr'
       Port = 9696
       Version = 'v1' }
)

$blocked = @()

foreach ($app in $apps) {
    try {
        $config = "D:\Docker\Volumes\$($app.Name)\config.xml"
        $key = ([xml](Get-Content $config -Raw)).Config.ApiKey

        if ([string]::IsNullOrWhiteSpace($key)) {
            throw 'API key unavailable'
        }

        $base = "http://127.0.0.1:$($app.Port)/api/$($app.Version)"

        $response = Invoke-WebRequest `
            "$base/command" `
            -Headers @{ 'X-Api-Key' = $key } `
            -TimeoutSec 10

        $body = $response.Content

        if ($body -is [byte[]]) {
            $body = [Text.Encoding]::UTF8.GetString($body)
        }

        $commands = @(ConvertFrom-Json -InputObject $body)

        $active = @($commands | Where-Object {
            $_.status -in @('started','queued','running') -and
            $_.name -match 'Search|Import|ApplicationIndexerSync|RefreshSeries|RefreshMovie|RefreshArtist|Rescan'
        })

        foreach ($command in $active) {
            $blocked += "$($app.Name): $($command.name) ID=$($command.id)"
        }
    } catch {
        $blocked += "$($app.Name): workload state unavailable"
    }
}

if ($blocked.Count -gt 0) {
    throw "DEPLOYMENT DEFERRED: $($blocked -join ' | ')"
}

Write-Host 'PASS: No protected media commands detected.'
