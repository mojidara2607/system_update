# launch.ps1 - Gets a job from the web backend onto the user's desktop.
#   dispatch (hidden, any session) -> picks the right window and starts it
#   elevate  (visible, user session) -> asks Windows for administrator rights
param(
    [ValidateSet('dispatch', 'elevate')][string]$Stage = 'dispatch',
    [ValidateSet('scan', 'update')][string]$Action = 'update',
    [string]$JobId = ''
)

. "$PSScriptRoot\common.ps1"
$ErrorActionPreference = 'Stop'

if ($JobId -notmatch '^[0-9a-f]{8,32}$') { Write-WpDebug "launch refused: bad id '$JobId'"; exit 1 }

if ($Stage -eq 'dispatch') {
    try {
        Write-WpDebug "dispatch $Action $JobId as $env:USERNAME"
        if ($Action -eq 'scan') {
            if ((Get-WpSessionId) -eq 0) { Start-WpOnDesktop 'check_updates.ps1' "-Quiet -ScanId $JobId" -Hidden }
            else { & "$PSScriptRoot\check_updates.ps1" -Quiet -ScanId $JobId }
        } else {
            $job = Read-WpJson $script:WpJobFile
            if (-not $job -or $job.jobId -ne $JobId) { throw 'The update request was replaced by a newer one.' }
            if ($job.asAdmin) { Start-WpOnDesktop 'launch.ps1' "-Stage elevate -JobId $JobId" }
            else { Start-WpOnDesktop 'update_worker.ps1' "-JobId $JobId" }
        }
    } catch {
        $msg = $_.Exception.Message
        Write-WpDebug "dispatch failed: $msg"
        if ($Action -eq 'scan') {
            Write-WpJson $script:WpScanFile ([ordered]@{ scanId = $JobId; state = 'error'; startedEpoch = (Get-WpEpoch); finishedEpoch = (Get-WpEpoch); error = $msg })
        } else {
            Add-WpText $script:WpLogFile "--> FAILED: $msg"
            Stop-WpJob $JobId 'error' $msg
        }
        exit 1
    }
    exit 0
}

# ------------------------------------------------------------ Stage elevate
if (Test-WpAdmin) {
    & "$PSScriptRoot\update_worker.ps1" -JobId $JobId
    exit
}

Initialize-WpConsole 'Winget Pulse - administrator permission' -KeepOnTop
if (Test-WpCancelled $JobId) { Stop-WpJob $JobId 'cancelled' 'Cancelled.'; exit 0 }

Write-Host '====================================================================' -ForegroundColor Yellow
Write-Host '  WINGET PULSE needs administrator permission' -ForegroundColor Yellow
Write-Host '====================================================================' -ForegroundColor Yellow
Write-Host ''
Write-Host '  Windows is asking "Do you want to allow this app to make changes?"'
Write-Host '  Click YES to start the updates.' -ForegroundColor Green
Write-Host ''
Write-Host '  No prompt visible? Click the flashing shield icon in the taskbar.' -ForegroundColor DarkGray

[void](Update-WpStatus $JobId @{
    isRunning = $true; phase = 'awaiting-uac'; step = ''; deadline = (Get-WpEpoch) + $script:WpUacLimit
    currentPackage = 'Waiting for you to click YES in the Windows permission prompt...' })
Add-WpText $script:WpLogFile ("[{0}] Waiting for the Windows permission prompt (UAC). Click YES." -f (Get-Date).ToString('HH:mm:ss'))
Write-WpDebug "asking for elevation, job $JobId"

try {
    $cmd = Get-WpConsoleCommand 'update_worker.ps1' "-JobId $JobId"
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $cmd.File
    $psi.Arguments = $cmd.Args
    $psi.Verb = 'runas'
    $psi.UseShellExecute = $true
    $psi.WorkingDirectory = $PSScriptRoot
    [void][Diagnostics.Process]::Start($psi)
    Write-WpDebug "elevation granted, job $JobId"
    # From here the worker reports in; give it time to start.
    [void](Update-WpStatus $JobId @{ deadline = (Get-WpEpoch) + $script:WpLaunchLimit })
} catch {
    $e = $_.Exception
    while ($e.InnerException) { $e = $e.InnerException }
    $msg = $e.Message
    $phase = 'error'
    if ($e -is [ComponentModel.Win32Exception] -and $e.NativeErrorCode -eq 1223) {
        $phase = 'cancelled'
        $msg = 'Windows permission was declined or not answered, so nothing was updated.'
    }
    Write-WpDebug "elevation failed ($phase): $msg"
    Add-WpText $script:WpLogFile ("[{0}] --> CANCELLED: {1}" -f (Get-Date).ToString('HH:mm:ss'), $msg)
    Stop-WpJob $JobId $phase $msg
    Write-Host ''
    Write-Host "  $msg" -ForegroundColor Red
    Wait-WpClose 8
}
