#requires -Version 7.0
[CmdletBinding()]
param(
  [Parameter(Mandatory)][ValidateSet('Pre','Post','CleanupPreview')][string]$Phase,
  [Parameter(Mandatory)][string]$Project,
  [Parameter(Mandatory)][string]$Service,
  [string]$Receipt,
  [int]$HealthTimeoutSeconds = 180
)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
$mapPath='D:\Docker\Maintenance\Canonical-Docker-Deploy\deployment-map.json'
$stateRoot='D:\Docker\Maintenance\WUD-Custom-Updates\receipts'
function Require($condition,[string]$message) { if (-not $condition) { throw $message } }
function DockerJson([string[]]$argv) {
  $output = & docker.exe @argv 2>&1
  if ($LASTEXITCODE -ne 0) { throw "Docker command failed: $($argv[0..([Math]::Min(2,$argv.Length-1))] -join ' ')" }
  $text = ($output -join "`n")
  return ($text | ConvertFrom-Json -Depth 100)
}
function GetContainer([string]$proj,[string]$svc) {
  $names = @(& docker.exe ps -a --filter "label=com.docker.compose.project=$proj" --filter "label=com.docker.compose.service=$svc" --format '{{.Names}}')
  Require ($LASTEXITCODE -eq 0) 'Docker listing failed'
  Require ($names.Count -eq 1) "Expected exactly one container for $proj/$svc, found $($names.Count)"
  $c = @(DockerJson @('inspect',$names[0]))[0]
  return $c
}
function Effective([object]$entry) {
  $argList = @('compose','-p',[string]$entry.Project,'--project-directory',[string]$entry.Directory)
  foreach ($f in @($entry.Files)) { $argList += @('-f',[string]$f) }
  $argList += @('config','--format','json')
  return (DockerJson $argList)
}
$map = @(Get-Content -LiteralPath $mapPath -Raw | ConvertFrom-Json -Depth 100)
$entries = @($map | Where-Object { $_.Project -ceq $Project })
Require ($entries.Count -eq 1) "Project is not uniquely registered: $Project"
$entry = $entries[0]
Require ($Service -cin @($entry.Services)) "Service not registered in project: $Service"
$config = Effective $entry
$matched = @($config.services.PSObject.Properties | Where-Object { $_.Name -ceq $Service })
Require ($matched.Count -eq 1) "Service missing from resolved Compose: $Service"
if ($Phase -eq 'CleanupPreview') {
  Write-Host "CLEANUP PREVIEW: $Project/$Service. No Docker resources will be deleted."
  & docker.exe image ls --filter dangling=true --format '{{.ID}} {{.Repository}}:{{.Tag}}'
  exit 0
}
$c = GetContainer $Project $Service
$name=[string]$c.Name
$name=$name.TrimStart('/')
$health = if ($null -ne $c.State.Health) { [string]$c.State.Health.Status } else { 'none' }
Require ($c.State.Running -eq $true) "Container not running: $name"
if ($Phase -eq 'Pre') {
  Require ($health -eq 'healthy') "Pre-update requires healthy container: $name status=$health"
  $imageId=[string]$c.Image
  $currentRef=[string]$c.Config.Image
  $stamp=Get-Date -Format 'yyyyMMdd-HHmmss'
  $safeProject=$Project -replace '[^a-zA-Z0-9_-]','_'
  $safeService=$Service -replace '[^a-zA-Z0-9_-]','_'
  $outDir=Join-Path $stateRoot "$stamp-$safeProject-$safeService"
  New-Item -ItemType Directory -Path $outDir -Force | Out-Null
  $file=Join-Path $outDir 'receipt.json'
  $record=[ordered]@{
    Timestamp=(Get-Date).ToString('o'); Project=$Project; Service=$Service
    ContainerName=$name; ContainerID=[string]$c.Id
    ImageReference=$currentRef; ImageID=$imageId
    Status='preflight-passed'; ComposeFiles=@($entry.Files)
  }
  $record | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $file -Encoding utf8
  Write-Host "PRE PASS: $Project/$Service healthy, image $($imageId.Substring(0,[Math]::Min($imageId.Length,19)))"
  Write-Host "RECEIPT: $file"
  Write-Host 'No image pull, build, deploy, or cleanup performed.'
  exit 0
}
Require (-not [string]::IsNullOrWhiteSpace($Receipt)) 'Post requires -Receipt path from Pre'
Require (Test-Path -LiteralPath $Receipt -PathType Leaf) "Receipt missing: $Receipt"
$r = Get-Content -LiteralPath $Receipt -Raw | ConvertFrom-Json -Depth 30
Require ($r.Project -ceq $Project -and $r.Service -ceq $Service) 'Receipt project/service mismatch'
$deadline=(Get-Date).AddSeconds($HealthTimeoutSeconds)
do {
  $c=GetContainer $Project $Service
  $health=if ($null -ne $c.State.Health) { [string]$c.State.Health.Status } else { 'none' }
  if ($c.State.Running -eq $true -and $health -eq 'healthy') { break }
  if ($health -eq 'unhealthy' -or $c.State.Running -ne $true) { throw "POST FAIL: $Project/$Service state=$health" }
  Start-Sleep -Seconds 5
} while ((Get-Date) -lt $deadline)
Require ($c.State.Running -eq $true -and $health -eq 'healthy') "POST TIMEOUT: $Project/$Service status=$health"
$record=[ordered]@{Timestamp=(Get-Date).ToString('o');Project=$Project;Service=$Service;OldImageID=[string]$r.ImageID;NewImageID=[string]$c.Image;ContainerName=([string]$c.Name).TrimStart('/');Health=$health;Status='postflight-passed'}
$out=Join-Path (Split-Path -Parent $Receipt) 'postflight.json'
$record | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $out -Encoding utf8
Write-Host "POST PASS: $Project/$Service healthy. Old and new image IDs recorded."
Write-Host "RESULT: $out"
Write-Host 'No cleanup performed. This is not an automatic rollback controller.'
