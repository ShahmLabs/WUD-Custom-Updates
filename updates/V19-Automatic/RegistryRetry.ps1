# Loaded only into the private dispatcher; no installed source changes.
function Protect-WudRegistryDiagnostic([string]$Message) {
    # Avoid preserving URLs, credentials, token values, or arbitrary response bodies.
    $clean = $Message -replace '(?i)https?://[^\s<>"'']+', '[url-redacted]'
    $clean = $clean -replace '(?i)(authorization|proxy-authorization|cookie|set-cookie|password|passwd|secret|access_token|refresh_token|token|credential|signature|sig|api[_-]?key)\s*[:=]\s*[^\r\n]+', '$1=[redacted]'
    $clean = $clean -replace '(?i)\b(?:bearer|basic)\s+\S+', '[credential-redacted]'
    $clean = $clean -replace '[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]', ''
    if ($clean.Length -gt 1800) { $clean = $clean.Substring(0,1800) }
    return $clean
}
function Get-WudRegistryRetryDecision([string]$Message,[int]$Attempt) {
    # Permanent errors win even if a transient phrase also occurs.
    if ($Message -match '(?i)\b(?:401|403|404)\b|unauthori[sz]ed|denied|forbidden|authentication required|manifest unknown|name unknown|not found|x509|certificate|invalid reference|no such host') { return -1 }
    if ($Attempt -ge 4) { return -1 }
    $transient = $Message -match '(?i)\b(?:429|500|502|503|504)\b|too many requests|toomanyrequests|rate.limit|timed?\s*out|timeout|deadline exceeded|connection reset|connection refused|unexpected EOF|temporary failure|temporarily unavailable|server misbehaving|TLS handshake timeout|a connection attempt failed because the connected party did not properly respond after a period of time|established connection failed because connected host has failed to respond|\bWSAETIMEDOUT\b|\bETIMEDOUT\b|\bWSAECONNRESET\b|\bECONNRESET\b|\bWSAECONNREFUSED\b|\bECONNREFUSED\b'
    if (-not $transient) { return -1 }
    $delay = @(2,5,10)[$Attempt-1]
    $retryHeader = [regex]::Match($Message,'(?im)\bRetry-After\s*:\s*([^\r\n]+)')
    if ($retryHeader.Success) {
        $value = $retryHeader.Groups[1].Value.Trim()
        $seconds = 0L
        $date = [datetimeoffset]::MinValue
        if ([long]::TryParse($value,[ref]$seconds)) {
            if ($seconds -lt 0 -or $seconds -gt 60) { return -1 }
        } elseif ([datetimeoffset]::TryParse($value,[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::AssumeUniversal,[ref]$date)) {
            $seconds = [long][Math]::Max(0,[Math]::Ceiling(($date-[datetimeoffset]::UtcNow).TotalSeconds))
            if ($seconds -gt 60) { return -1 }
        } else { return -1 }
        $delay = [Math]::Max($delay,$seconds)
    }
    return [int]$delay
}
function Invoke-ManagedDocker([string[]]$a) {
    if ($a.Count -lt 4 -or $a[0] -cne 'buildx' -or $a[1] -cne 'imagetools' -or $a[2] -cne 'inspect') {
        return Invoke-ManagedDockerOnce $a
    }
    for ($attempt=1; $attempt -le 4; $attempt++) {
        try { return Invoke-ManagedDockerOnce $a }
        catch {
            $message = $_.Exception.Message
            $delay = Get-WudRegistryRetryDecision $message $attempt
            $safe = Protect-WudRegistryDiagnostic $message
            if ($delay -lt 0) { throw "Registry read failed after $attempt attempt(s): $safe" }
            Write-Warning "Registry read attempt $attempt failed: $safe. Retrying in $delay seconds."
            Start-Sleep -Seconds $delay
        }
    }
    throw 'Registry retry exhausted.'
}
