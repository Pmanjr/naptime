# Runs tool/zte_smoke.dart against a real ZTE F1611A.
#
# The password is typed at a hidden prompt, lives in this process's
# environment only for the duration of the run, and is removed afterwards.
# Nothing is written to disk.
#
#   .\tool\zte_smoke.ps1                    # lists devices, then asks which
#   .\tool\zte_smoke.ps1 -Target my-phone   # hostname (or part of it)
param(
    [string]$Target = '',
    [int]$Seconds = 60,
    [string]$RouterHost = '192.168.1.1',
    [string]$User = 'admin',
    # Read-only diagnostics: log in and report how the router answers.
    [switch]$Probe
)

$ErrorActionPreference = 'Stop'
Set-Location (Split-Path $PSScriptRoot -Parent)

$names = 'NAPTIME_PASS', 'NAPTIME_HOST', 'NAPTIME_USER', 'NAPTIME_TARGET',
         'NAPTIME_SECONDS', 'NAPTIME_LIST_ONLY', 'NAPTIME_PROBE'
$secure = Read-Host -AsSecureString 'Router admin password'
try {
    $env:NAPTIME_PASS = [System.Net.NetworkCredential]::new('', $secure).Password
    $env:NAPTIME_HOST = $RouterHost
    $env:NAPTIME_USER = $User
    $env:NAPTIME_SECONDS = "$Seconds"

    if ($Probe) {
        $env:NAPTIME_PROBE = '1'
        dart run tool/zte_smoke.dart
        return
    }

    if (-not $Target) {
        $env:NAPTIME_LIST_ONLY = '1'
        dart run tool/zte_smoke.dart
        if ($LASTEXITCODE -ne 0) { return }
        Remove-Item Env:NAPTIME_LIST_ONLY
        $Target = Read-Host 'Hostname (or part of it) of the device to block, empty to stop'
        if (-not $Target) { return }
    }

    $env:NAPTIME_TARGET = $Target
    dart run tool/zte_smoke.dart
    Write-Host "Exit code: $LASTEXITCODE"
}
finally {
    foreach ($name in $names) {
        Remove-Item "Env:$name" -ErrorAction SilentlyContinue
    }
    $secure.Dispose()
}
