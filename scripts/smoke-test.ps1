<#
.SYNOPSIS
    Installs, starts and removes the release files on this machine.

.DESCRIPTION
    Meant for throwaway Windows machines such as CI runners; needs administrator rights.
    Checks for the installer and for the portable executable that the service is
    registered, runs and answers on its pipe, and that the control panel opens.

.EXAMPLE
    pwsh scripts/smoke-test.ps1 -Directory dist -Version 1.0.0
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string]$Directory,
    [Parameter(Mandatory)] [string]$Version
)

$ErrorActionPreference = "Stop"
$serviceName = "SqlBackupService"

function Test-ServiceInstalled {
    sc.exe query $serviceName | Out-Null
    return $LASTEXITCODE -eq 0
}

function Invoke-Program([string]$Path, [string[]]$Arguments) {
    $process = Start-Process $Path -ArgumentList $Arguments -PassThru
    # The timeout matters: a failing app shows a message box and would wait forever.
    if (-not $process.WaitForExit(180000)) {
        $process.Kill()
        throw "$Path $Arguments did not finish within 3 minutes."
    }
    if ($process.ExitCode -ne 0) { throw "$Path $Arguments failed with exit code $($process.ExitCode)." }
}

function Invoke-ServicePing {
    $pipe = [System.IO.Pipes.NamedPipeClientStream]::new(".", "SqlBackup.Control.v1", [System.IO.Pipes.PipeDirection]::InOut)
    try {
        $pipe.Connect(30000)
        $request = [System.Text.Encoding]::UTF8.GetBytes('{"type":"ping"}' + "`n")
        $pipe.Write($request, 0, $request.Length)
        $response = [System.IO.StreamReader]::new($pipe).ReadLine() | ConvertFrom-Json
    }
    finally {
        $pipe.Dispose()
    }
    if (-not $response.ok) { throw "The service answered with an error: $($response.error)" }
    if ($response.payload.version -ne $Version) {
        throw "The service reports version $($response.payload.version), expected $Version."
    }
}

function Assert-ServiceWorks {
    $service = Get-Service $serviceName
    try { $service.WaitForStatus("Running", [TimeSpan]::FromSeconds(60)) } finally { $service.Dispose() }
    # Back-to-back requests, like the control panel sends them.
    foreach ($i in 1..20) { Invoke-ServicePing }
    Write-Host "  Service is running and answers as version $Version"
}

function Assert-ControlPanelOpens([string]$Path) {
    $process = Start-Process $Path -PassThru
    if ($process.WaitForExit(15000)) { throw "The control panel closed with exit code $($process.ExitCode)." }
    $process.Refresh()
    Write-Host "  Control panel is open (window title: '$($process.MainWindowTitle)')"
    $process.Kill()
    $process.WaitForExit()
}

function Assert-ServiceRemoved {
    foreach ($i in 1..30) {
        if (-not (Test-ServiceInstalled)) {
            Write-Host "  Service is removed"
            return
        }
        Start-Sleep -Seconds 1
    }
    throw "The service is still registered after uninstalling."
}

if (Test-ServiceInstalled) {
    throw "$serviceName is already installed here. This test would replace and remove it, so it stops."
}

$setup = (Resolve-Path (Join-Path $Directory "SqlBackupSetup-$Version.exe")).Path
$portable = (Resolve-Path (Join-Path $Directory "SqlBackup-$Version-portable.exe")).Path
$installDir = Join-Path $env:ProgramFiles "SqlBackup"

Write-Host "Installer"
Invoke-Program $setup @("/VERYSILENT", "/SUPPRESSMSGBOXES", "/NORESTART")
Assert-ServiceWorks
Assert-ControlPanelOpens (Join-Path $installDir "App/SqlBackup.App.exe")
Invoke-Program (Join-Path $installDir "unins000.exe") @("/VERYSILENT", "/SUPPRESSMSGBOXES", "/NORESTART")
Assert-ServiceRemoved

Write-Host "Portable executable"
Invoke-Program $portable @("--install-service")
Assert-ServiceWorks
Write-Host "  Reinstalling over the running service"
Invoke-Program $portable @("--install-service")
Assert-ServiceWorks
Assert-ControlPanelOpens $portable
Invoke-Program $portable @("--uninstall-service")
Assert-ServiceRemoved

Write-Host "Smoke test passed" -ForegroundColor Green
$global:LASTEXITCODE = 0
