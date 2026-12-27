#requires -Version 7.5
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'V18Contract.ps1')
$probe = @('CMD-SHELL','curl --silent --fail http://localhost:${PORT:-8080}/health | jq -ne ''input.status == true'' || exit 1')
$fixture = @{
    Name='/open-webui';HostConfig=@{Memory=2147483648L;MemorySwap=4294967296L;RestartPolicy=@{Name='unless-stopped'};PortBindings=@{'8080/tcp'=@(@{HostIp='127.0.0.1';HostPort='3000'})}}
    Config=@{Labels=@{'com.docker.compose.project'='local-webui';'com.docker.compose.service'='open-webui';'wud.trigger.dockercompose.webui.enabled'='true';'wud.trigger.docker.autoupdate.enabled'='true';'wud.trigger.docker.manual.enabled'='false'};Env=@('OLLAMA_BASE_URL=http://local-ollama:11434');Healthcheck=@{Test=$probe}}
    NetworkSettings=@{Networks=@{'homelab-network'=@{Aliases=@('local-open-webui','open-webui')}}}
    Mounts=@(@{Destination='/app/backend/data';Type='bind';RW=$true;Source='D:\Docker\Volumes\open-webui'})
}
$composeFixture = @{
    container_name='open-webui';mem_limit='2048m';memswap_limit='4096m';restart='unless-stopped';environment=@{OLLAMA_BASE_URL='http://local-ollama:11434'}
    labels=@{'wud.trigger.dockercompose.webui.enabled'='true';'wud.trigger.docker.autoupdate.enabled'='true';'wud.trigger.docker.manual.enabled'='false'}
    ports=@(@{published='3000';target=8080;host_ip='127.0.0.1';protocol='tcp'})
    networks=@{'ai-network'=@{aliases=@('local-open-webui','open-webui')}}
    volumes=@(@{target='/app/backend/data';type='bind';source='D:/Docker/Volumes/open-webui'})
    healthcheck=@{test=@($probe[0],$probe[1].Replace('${PORT:-8080}','$${PORT:-8080}'))}
}
function Copy-Fixture($value) { ConvertFrom-Json -InputObject ($value | ConvertTo-Json -Depth 20) -AsHashtable }
function Assert-Rejected([scriptblock]$operation,[string]$label) {
    $rejected=$false
    try { & $operation } catch { $rejected=$true }
    if (-not $rejected) { throw "Negative fixture unexpectedly passed: $label" }
}
Assert-V18LiveContract $fixture
Assert-V18ComposeContract $composeFixture -RequireHealth
$negative = Copy-Fixture $fixture; $negative.HostConfig.Memory=0; Assert-Rejected { Assert-V18LiveContract $negative } 'unlimited RAM'
$negative = Copy-Fixture $fixture; $negative.HostConfig.MemorySwap=-1; Assert-Rejected { Assert-V18LiveContract $negative } 'unlimited swap'
$negative = Copy-Fixture $fixture; $negative.NetworkSettings.Networks['homelab-network'].Aliases=@('open-webui'); Assert-Rejected { Assert-V18LiveContract $negative } 'missing alias'
$negative = Copy-Fixture $fixture; $negative.HostConfig.PortBindings['8080/tcp'][0].HostIp='0.0.0.0'; Assert-Rejected { Assert-V18LiveContract $negative } 'public port'
$negative = Copy-Fixture $fixture; $negative.Config.Labels['wud.trigger.docker.autoupdate.enabled']='false'; Assert-Rejected { Assert-V18LiveContract $negative } 'automatic trigger drift'
$negative = Copy-Fixture $fixture; $negative.Config.Labels['wud.trigger.docker.manual.enabled']='true'; Assert-Rejected { Assert-V18LiveContract $negative } 'manual trigger enabled'
$negative = Copy-Fixture $fixture; $negative.Config.Healthcheck.Test=@('CMD-SHELL','exit 0'); Assert-Rejected { Assert-V18LiveContract $negative } 'weakened healthcheck'
$negative = Copy-Fixture $fixture; $negative.Mounts[0].RW=$false; Assert-Rejected { Assert-V18LiveContract $negative } 'readonly data'
$negative = Copy-Fixture $composeFixture; $null = $negative.Remove('healthcheck'); Assert-Rejected { Assert-V18ComposeContract $negative -RequireHealth } 'missing explicit healthcheck'
$negative = Copy-Fixture $composeFixture; $negative.healthcheck.disable=$true; Assert-Rejected { Assert-V18ComposeContract $negative -RequireHealth } 'disabled healthcheck'
$negative = Copy-Fixture $composeFixture; $negative.mem_limit='4096m'; Assert-Rejected { Assert-V18ComposeContract $negative -RequireHealth } 'Compose RAM drift'
$negative = Copy-Fixture $composeFixture; $negative.memswap_limit='2048m'; Assert-Rejected { Assert-V18ComposeContract $negative -RequireHealth } 'Compose swap drift'
Write-Host 'PASS: 14 V18 resource, network, port, trigger and healthcheck contract fixtures.'
