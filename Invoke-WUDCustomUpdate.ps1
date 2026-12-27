#requires -Version 7.0
[CmdletBinding()]
param(
    [ValidateSet('Scan','Preflight','Deploy')][string]$Action = 'Scan',
    [string]$Project,
    [string]$Service,
    [string]$CandidateImage,
    [switch]$ConfirmDeploy,
    [int]$HealthTimeoutSeconds = 240
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$mapPath = 'D:\Docker\Maintenance\Canonical-Docker-Deploy\deployment-map.json'
$receiptRoot = 'D:\Docker\Maintenance\WUD-Custom-Updates\Receipts'
function Require([bool]$Okay, [string]$Message) { if (-not $Okay) { throw $Message } }
function Docker([string[]]$Arguments) {
    $result = @(& docker.exe @Arguments 2>&1)
    if ($LASTEXITCODE -ne 0) { throw "Docker command failed ($($Arguments[0..([Math]::Min($Arguments.Count - 1, 3))] -join ' ')): $($result -join ' ')" }
    return $result
}
function ReadJson([string[]]$Arguments) {
    $raw = @(Docker $Arguments)
    return ConvertFrom-Json -InputObject ($raw -join "`n") -AsHashtable -Depth 100
}
function ReadInspect([string]$Name) {
    $records = @(ReadJson @('inspect',$Name))
    Require ($records.Count -eq 1) "Expected one container: $Name"
    return $records[0]
}
function ComposeArgs($Entry) {
    $a = @('compose','-p',[string]$Entry.Project,'--project-directory',[string]$Entry.Directory)
    foreach ($file in @($Entry.Files)) {
        Require (Test-Path -LiteralPath ([string]$file) -PathType Leaf) "Compose file missing: $file"
        $a += @('-f',[string]$file)
    }
    return ,$a
}
function ReadComposition($Entry) {
    $a = ComposeArgs $Entry
    return ReadJson ($a + @('config','--format','json'))
}
function GetImageId([string]$Reference) {
    $raw = @(Docker @('image','inspect',$Reference,'--format','{{.Id}}'))
    return [string]$raw[0]
}
function WaitHealthy([string]$Name, [int]$TimeoutSeconds) {
    $start = Get-Date
    while (((Get-Date) - $start).TotalSeconds -lt $TimeoutSeconds) {
        try {
            $c = ReadInspect $Name
            $status = if ($c['State'].Contains('Health')) { [string]$c['State']['Health']['Status'] } else { 'missing' }
            if ($status -eq 'healthy') { return $true }
            if ($status -eq 'unhealthy' -or -not [bool]$c['State']['Running']) { return $false }
        } catch { }
        Start-Sleep -Seconds 5
    }
    return $false
}
Require (Test-Path -LiteralPath $mapPath -PathType Leaf) "Deployment map missing: $mapPath"
$map = @(Get-Content -LiteralPath $mapPath -Raw | ConvertFrom-Json -AsHashtable -Depth 100)
if ($Action -eq 'Scan') {
    $names = @(Docker @('ps','--format','{{.Names}}'))
    $rows = [System.Collections.Generic.List[object]]::new()
    $healthy = 0
    foreach ($name in $names) {
        if ([string]::IsNullOrWhiteSpace([string]$name)) { continue }
        $c = ReadInspect ([string]$name)
        $image = [string]$c['Config']['Image']
        $health = if ($c['State'].Contains('Health')) { [string]$c['State']['Health']['Status'] } else { 'none' }
        if ($health -eq 'healthy') { $healthy++ }
        $labels = $c['Config']['Labels']
        $owner = if ($labels -and $labels.Contains('com.docker.compose.project')) { [string]$labels['com.docker.compose.project'] } else { '' }
        $svc = if ($labels -and $labels.Contains('com.docker.compose.service')) { [string]$labels['com.docker.compose.service'] } else { '' }
        $rows.Add([pscustomobject]@{
            Container=[string]$name; Project=$owner; Service=$svc; Image=$image;
            IsCustom=($image -like 'local/*'); Health=$health;
            Mapped=(@($map | Where-Object { $_['Project'] -ceq $owner }).Count -eq 1)
        })
    }
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $folder = Join-Path ([Environment]::GetFolderPath('Desktop')) "WUD-Custom-Image-Audit-$stamp"
    New-Item -ItemType Directory -Path $folder -Force | Out-Null
    $rows.ToArray() | Export-Csv -LiteralPath (Join-Path $folder 'containers.csv') -NoTypeInformation -Encoding utf8
    $custom = @($rows.ToArray() | Where-Object IsCustom)
    Write-Host "HEALTH: $healthy/$($rows.Count) healthy"
    Write-Host "CUSTOM IMAGES: $($custom.Count)"
    $custom | Select-Object Container,Project,Service,Image,Health,Mapped | Format-Table -AutoSize
    Write-Host "REPORT: $folder"
    $wud = @($rows.ToArray() | Where-Object Container -eq 'wud')
    if ($wud.Count -eq 1) {
        $inspect = ReadInspect 'wud'
        $labels = $inspect['Config']['Labels']
        $envKeys = @($inspect['Config']['Env'] | ForEach-Object { ([string]$_).Split('=',2)[0] } | Where-Object { $_ -like 'WUD_TRIGGER_*' -or $_ -like 'WUD_WATCHER_*' })
        Write-Host "WUD WATCHER/TRIGGER ENVIRONMENT VARIABLE NAMES (values not printed): $($envKeys -join ', ')"
    }
    Write-Host 'SCAN ONLY: No images built, pulled, tagged, or deployed.'
    exit 0
}
Require (-not [string]::IsNullOrWhiteSpace($Project)) '-Project required'
Require (-not [string]::IsNullOrWhiteSpace($Service)) '-Service required'
Require (-not [string]::IsNullOrWhiteSpace($CandidateImage)) '-CandidateImage required'
$entries = @($map | Where-Object { $_['Project'] -ceq $Project })
Require ($entries.Count -eq 1) 'Project absent or ambiguous in reconciled deployment map'
$entry = $entries[0]
$compose = ReadComposition $entry
Require ($compose['services'].Contains($Service)) "Service $Service absent from Compose"
$serviceCfg = $compose['services'][$Service]
Require ($serviceCfg.Contains('container_name')) 'No stable container name'
$name = [string]$serviceCfg['container_name']
$canonicalImage = [string]$serviceCfg['image']
Require ($canonicalImage -clike 'local/*') 'This controller only deploys custom local/* images'
Require ($CandidateImage -clike 'local/*') 'Candidate must be a locally built local/* image'
Require ($CandidateImage -cne $canonicalImage) 'Candidate must use a distinct staging tag'
Require ($Project -cne 'nextcloud-aio') 'Nextcloud AIO is excluded'
$live = ReadInspect $name
Require ([bool]$live['State']['Running']) 'Container not running'
Require ($live['State'].Contains('Health')) 'Container has no Docker healthcheck'
Require ([string]$live['State']['Health']['Status'] -eq 'healthy') 'Current container is not healthy'
$labels = $live['Config']['Labels']
Require ([string]$labels['com.docker.compose.project'] -ceq $Project -and [string]$labels['com.docker.compose.service'] -ceq $Service) 'Compose project/service mismatch'
$oldImageId = [string]$live['Image']
$canonicalImageId = GetImageId $canonicalImage
Require ($oldImageId -ceq $canonicalImageId) 'Running image differs from canonical tag. Reconcile before deploying.'
$candidateId = GetImageId $CandidateImage
Require ($candidateId -cne $oldImageId) 'Candidate image ID is identical to running image'
Require ($HealthTimeoutSeconds -ge 30 -and $HealthTimeoutSeconds -le 900) 'HealthTimeoutSeconds must be 30..900'
Write-Host "PREFLIGHT PASS: $Project/$Service, current=$canonicalImage, candidate=$CandidateImage"
Write-Host "Current image: $oldImageId"
Write-Host "Candidate image: $candidateId"
Write-Host 'No custom image build is attempted. Candidate must already exist locally.'
if ($Action -eq 'Preflight') { Write-Host 'DRY RUN PASS: no Docker changes.'; exit 0 }
Require ([bool]$ConfirmDeploy) 'Deployment blocked. Add -ConfirmDeploy to authorize this specific image deployment.'
# MEDIA-WORKLOAD-GUARD-V1
& (Join-Path $PSScriptRoot 'Assert-MediaWorkloadIdle.ps1') -Service $Service

# Preserve an immutable rollback tag before replacing the canonical local tag.
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$rollbackTag = "local/wud-rollback-$($Service.ToLowerInvariant()):$stamp"
New-Item -ItemType Directory -Path $receiptRoot -Force | Out-Null
$receipt = Join-Path $receiptRoot "$($Project)-$($Service)-$stamp.json"
$record = [ordered]@{Timestamp=$stamp;Project=$Project;Service=$Service;Container=$name;CanonicalImage=$canonicalImage;PriorImageId=$oldImageId;CandidateImage=$CandidateImage;CandidateImageId=$candidateId;RollbackTag=$rollbackTag;Status='STARTED'}
$record | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $receipt -Encoding utf8
$a = ComposeArgs $entry
$wasTagged = $false
try {
    $null = Docker @('image','tag',$oldImageId,$rollbackTag)
    $wasTagged = $true
    $null = Docker @('image','tag',$candidateId,$canonicalImage)
    Write-Host "DEPLOYING: $name (only this service, no pull/build/dependencies)"
    $null = Docker ($a + @('up','-d','--no-deps','--no-build','--pull','never','--force-recreate',$Service))
    if (-not (WaitHealthy $name $HealthTimeoutSeconds)) { throw 'Replacement did not become healthy within timeout' }
    $deployed = ReadInspect $name
    Require ([string]$deployed['Image'] -ceq $candidateId) 'Replacement image ID differs from selected candidate'
    $record['Status'] = 'DEPLOYED_HEALTHY'
    Write-Host "UPDATE PASS: $name healthy, image ID verified" -ForegroundColor Green
} catch {
    $failure = $_.Exception.Message
    Write-Warning "DEPLOY FAILED: $failure. Restoring image tag and previous Compose image."
    if ($wasTagged) {
        try {
            $null = Docker @('image','tag',$oldImageId,$canonicalImage)
            $null = Docker ($a + @('up','-d','--no-deps','--no-build','--pull','never','--force-recreate',$Service))
            if (-not (WaitHealthy $name $HealthTimeoutSeconds)) { throw 'Restored container did not become healthy' }
            $restored = ReadInspect $name
            Require ([string]$restored['Image'] -ceq $oldImageId) 'Rollback image ID mismatch'
            $record['Status'] = 'ROLLED_BACK_HEALTHY'
            Write-Host "ROLLBACK PASS: $name running original image and healthy" -ForegroundColor Yellow
        } catch {
            $record['Status'] = 'ROLLBACK_FAILED'
            Write-Warning "ROLLBACK FAILED: $($_.Exception.Message)"
        }
    } else { $record['Status']='FAILED_BEFORE_TAGGING' }
    throw "Update did not complete: $failure. Final status: $($record['Status'])"
} finally {
    $record | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $receipt -Encoding utf8
    Write-Host "PRIVATE RECEIPT: $receipt"
}

