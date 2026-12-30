#requires -Version 7.5
param([string]$Runner)
if (!$Runner) {
    $Runner = Join-Path $PSScriptRoot 'Invoke-WUDV19Automatic.ps1'
    if (!(Test-Path -LiteralPath $Runner)) { $Runner = Join-Path $PSScriptRoot '..\coordinator\Invoke-WUDV19Automatic.ps1' }
}
$ErrorActionPreference = 'Stop'
# Load only the transforms. Running the full entry point would contact production.
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($Runner, [ref]$null, [ref]$errors)
if ($errors) { throw $errors[0] }
foreach ($fn in $ast.EndBlock.Statements) {
    if ($fn -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $fn.Name -in 'Replace-Exact','Open-TransactionLock','Add-TransactionLock') {
        . ([scriptblock]::Create($fn.Extent.Text))
    }
}
$root = [IO.Directory]::CreateTempSubdirectory('wud-lock-').FullName
try {
    foreach ($pair in @(@('$runLock','coordinator.lock'),@('$lock','managed-update.lock'))) {
        $variable,$name = $pair
        $source = "$variable=[IO.File]::Open((Join-Path `$root '$name'),'OpenOrCreate','ReadWrite','None')"
        $generated = Add-TransactionLock $source $variable $name
        $fixture = Join-Path $root 'check.ps1'
        [IO.File]::WriteAllText($fixture, $generated + [char]10 + $variable)
        $held = [IO.File]::Open((Join-Path $root $name),'OpenOrCreate','ReadWrite','None')
        try {
            $DashboardId = 'interactive'
            try { & $fixture; throw 'Dashboard waited on a busy lock' }
            catch { if ($_.Exception.Message -ne 'Update lock busy') { throw } }
            $DashboardId = ''
            # Release only when the scheduled path actually retries.
            $acquired = & {
                function Start-Sleep { param($Milliseconds) $held.Dispose() }
                & $fixture
            }
            try {
                if ($held.CanWrite -or !$acquired.CanWrite) { throw 'Missing lock retry' }
            } finally { $acquired.Dispose() }
        } finally { $held.Dispose() }
        try { Add-TransactionLock ($source + $source) $variable $name; throw 'Duplicate anchor accepted' }
        catch { if ($_.Exception.Message -notlike 'Unexpected source anchor count:*') { throw } }
    }
    Write-Host 'PASS: automatic coordinator and dispatcher retry, dashboard conflict, exact anchors'
} finally {
    foreach ($leaf in 'check.ps1','coordinator.lock','managed-update.lock') {
        [IO.File]::Delete((Join-Path $root $leaf))
    }
    [IO.Directory]::Delete($root)
}
