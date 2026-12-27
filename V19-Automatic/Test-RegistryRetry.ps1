$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'RegistryRetry.ps1')
$windowsTimeout = 'Docker registry command failed (exit 1): ERROR: failed to do request: Head "[url-redacted]": dial tcp 140.82.121.34:443: connectex: A connection attempt failed because the connected party did not properly respond after a period of time, or established connection failed because connected host has failed to respond.'
$cases=@(
    @('HTTP 503',1,2),@('HTTP 502',2,5),@('HTTP 504',3,10),@('HTTP 500',4,-1),
    @('HTTP 429',1,2),@("HTTP 429`nRetry-After: 20",1,20),@("HTTP 429`nRetry-After: 120",1,-1),
    @("HTTP 429`nRetry-After: invalid",1,-1),@('401 unauthorized timeout',1,-1),@('403 forbidden',1,-1),
    @('404 manifest unknown',1,-1),@('x509 certificate error',1,-1),@('no such host',1,-1),
    @('connection reset by peer',2,5),@('unexpected EOF',3,10),@('read-only command timed out',1,2),
    @('unknown exit 1',1,-1),@('temporary failure in name resolution',1,2),
    @($windowsTimeout,1,2),@($windowsTimeout,2,5),@($windowsTimeout,3,10),@($windowsTimeout,4,-1),
    @('connectex: A connection attempt failed because the connected party did not properly respond after a period of time',1,2),
    @('connectex: established connection failed because connected host has failed to respond',1,2),
    @('WSAETIMEDOUT',1,2),@('ETIMEDOUT',1,2),@('WSAECONNRESET',2,5),@('ECONNRESET',2,5),
    @('WSAECONNREFUSED',3,10),@('ECONNREFUSED',3,10),
    @("HTTP 401 $windowsTimeout",1,-1),@("x509 certificate error $windowsTimeout",1,-1),
    @('connectex: unknown error',1,-1)
)
foreach($case in $cases){if((Get-WudRegistryRetryDecision $case[0] $case[1]) -ne $case[2]){throw "Retry fixture failed: $($case[0])"}}
$redacted=Protect-WudRegistryDiagnostic "https://user:pass@example.com/path?token=abc`nAuthorization: Bearer secretvalue`npassword=hidden"
if($redacted -match 'user:pass|secretvalue|hidden|token=abc'){throw 'Diagnostic redaction fixture failed'}
$script:Calls=0;$script:Sleeps=@();$script:FailCount=2;$script:Failure='HTTP 503'
function Invoke-ManagedDockerOnce([string[]]$a){$script:Calls++;if($script:Calls -le $script:FailCount){throw $script:Failure};'Digest: sha256:test'}
function Start-Sleep([int]$Seconds){$script:Sleeps+= $Seconds}
$result=Invoke-ManagedDocker @('buildx','imagetools','inspect','fixture')
if($result -cne 'Digest: sha256:test' -or $script:Calls -ne 3 -or ($script:Sleeps -join ',') -cne '2,5'){throw 'Transient recovery fixture failed'}
$script:Calls=0;$script:Sleeps=@();$script:FailCount=99
try {Invoke-ManagedDocker @('buildx','imagetools','inspect','fixture');throw 'Unexpected success'}catch{if($_.Exception.Message -notmatch 'after 4 attempt'){throw}}
if($script:Calls -ne 4 -or ($script:Sleeps -join ',') -cne '2,5,10'){throw 'Retry exhaustion fixture failed'}
$script:Calls=0;$script:Sleeps=@();$script:Failure='HTTP 401 unauthorized'
try {Invoke-ManagedDocker @('buildx','imagetools','inspect','fixture');throw 'Unexpected success'}catch{if($_.Exception.Message -notmatch 'after 1 attempt'){throw}}
if($script:Calls -ne 1 -or $script:Sleeps.Count){throw 'Permanent error fixture failed'}
$script:Calls=0;$script:Sleeps=@();$script:Failure='HTTP 503'
try {Invoke-ManagedDocker @('pull','fixture');throw 'Unexpected success'}catch{if($_.Exception.Message -cne 'HTTP 503'){throw}}
if($script:Calls -ne 1 -or $script:Sleeps.Count){throw 'Mutation isolation fixture failed'}
$script:Calls=0;$script:Sleeps=@();$script:FailCount=2;$script:Failure=$windowsTimeout
$result=Invoke-ManagedDocker @('buildx','imagetools','inspect','fixture')
if($result -cne 'Digest: sha256:test' -or $script:Calls -ne 3 -or ($script:Sleeps -join ',') -cne '2,5'){throw 'Windows timeout recovery fixture failed'}
$script:Calls=0;$script:Sleeps=@();$script:FailCount=99
try {Invoke-ManagedDocker @('buildx','imagetools','inspect','fixture');throw 'Unexpected success'}catch{if($_.Exception.Message -notmatch 'after 4 attempt'){throw}}
if($script:Calls -ne 4 -or ($script:Sleeps -join ',') -cne '2,5,10'){throw 'Windows timeout exhaustion fixture failed'}
Write-Host "PASS: $($cases.Count+7) registry retry, redaction and mutation isolation fixtures."
