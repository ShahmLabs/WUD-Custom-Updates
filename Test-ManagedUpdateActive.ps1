$ErrorActionPreference = 'Stop'

$lockPath = 'D:\Docker\Maintenance\WUD-Custom-Updates\managed-update.lock'

try {
    $handle = [IO.File]::Open(
        $lockPath,
        'OpenOrCreate',
        'ReadWrite',
        'None'
    )

    $handle.Dispose()
    return $false
} catch [IO.IOException] {
    return $true
}
