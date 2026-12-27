#requires -Version 7.5
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'RegistryRetry.ps1')
. (Join-Path $PSScriptRoot 'ImmutablePull.ps1')
$cases=@(
 @('not found',1,$false,-1),@('not found',1,$true,2),@('manifest unknown',2,$true,5),@('404',3,$true,10),@('404',4,$true,-1),
 @('401 not found',1,$true,-1),@('403 timeout',1,$true,-1),@('x509 not found',1,$true,-1),@('HTTP 503',1,$false,2),@('timeout',3,$false,10),@('unknown error',1,$false,-1),@('HTTP 429',4,$true,-1)
)
foreach ($case in $cases) { if ((Get-V19PullRetryDelay $case[0] $case[1] $case[2]) -ne $case[3]) { throw "Pull fixture failed: $($case[0])" } }
$script:Pulls=0; $script:Checks=0; $script:Sleeps=@();$script:BadIdentity=$false;$script:PullFailure='not found'
$script:FixtureCandidate='ghcr.io/open-webui/open-webui@sha256:'+('a'*64)
function Assert-V19ImmutableReference([string]$Candidate) { $script:Checks++; if ($Candidate -cne $script:FixtureCandidate) {throw 'wrong candidate'}; 'sha256:'+('b'*64) }
function Start-Sleep([int]$Seconds) { $script:Sleeps+=$Seconds }
function Invoke-V19DockerProcess([string[]]$Arguments,[int]$TimeoutSeconds) {
 if ($Arguments[0] -eq 'pull') {
  if (($Arguments -join '|') -cne ('pull|--platform|linux/amd64|'+$script:FixtureCandidate)) {throw 'pull arguments mismatch'}
  $script:Pulls++; if ($script:Pulls -eq 1) {return @{ExitCode=1;Stderr=$script:PullFailure;Stdout=''}}
  return @{ExitCode=0;Stderr='';Stdout=''}
 }
 if (($Arguments -join '|') -cne ('image|inspect|'+$script:FixtureCandidate)) {throw 'unexpected command'}
 $platform=if($script:BadIdentity){'arm64'}else{'amd64'}
 return @{ExitCode=0;Stderr='';Stdout=(ConvertTo-Json -InputObject @(@{Os='linux';Architecture=$platform;RepoDigests=@($script:FixtureCandidate);Id=('sha256:'+('a'*64))}) -Compress)}
}
Invoke-V19ImmutablePull $script:FixtureCandidate
if ($script:Pulls -ne 2 -or $script:Checks -ne 3 -or ($script:Sleeps -join ',') -cne '2') {throw '404 recovery fixture failed'}
$script:Pulls=0;$script:Checks=0;$script:Sleeps=@();$script:PullFailure='401 unauthorized'
try { Invoke-V19ImmutablePull $script:FixtureCandidate; throw 'unexpected success' } catch { if ($_.Exception.Message -notmatch 'failed after 1 attempt') {throw} }
if ($script:Pulls -ne 1 -or $script:Sleeps.Count) {throw 'auth rejection fixture failed'}
$script:Pulls=1;$script:BadIdentity=$true
try {Invoke-V19ImmutablePull $script:FixtureCandidate;throw 'unexpected success'} catch {if($_.Exception.Message -cne 'Pulled image identity or platform mismatch.'){throw}}
Write-Host 'PASS: 15 immutable pull decision, recovery and identity fixtures.'
