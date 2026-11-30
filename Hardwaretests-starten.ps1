$ErrorActionPreference = 'Stop'
$scriptPath = Join-Path $PSScriptRoot 'scripts\diagnostics\HardwareStability.ps1'
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    $arguments = '-NoProfile -NoExit -ExecutionPolicy Bypass -File "{0}" -SelectTests' -f $scriptPath
    Start-Process -FilePath powershell.exe -Verb RunAs -ArgumentList $arguments
    return
}
& $scriptPath -SelectTests
