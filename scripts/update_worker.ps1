# update_worker.ps1 - Runs the updates of one job in a visible console window.
# Normal use:  -JobId <id>            (job.json was written by the web backend)
# Manual use:  -Target ALL_USER | ALL_ADMIN | ALL | id1,id2
param(
    [string]$JobId = '',
    [string]$Target = '',
    [switch]$NoPause
)

. "$PSScriptRoot\common.ps1"
$ErrorActionPreference = 'Stop'

$PackageTimeoutSec = 2700
$RetryWaitSec = 20
if ($env:WINGET_PULSE_WAIT) { $RetryWaitSec = [int]$env:WINGET_PULSE_WAIT }
if ($env:WINGET_PULSE_TIMEOUT) { $PackageTimeoutSec = [int]$env:WINGET_PULSE_TIMEOUT }

Initialize-WpConsole 'Winget Pulse - updating'

function Write-Log {
    param([string]$Message, [ConsoleColor]$Color = 'Gray')
    $line = "[{0}] {1}" -f (Get-Date).ToString('HH:mm:ss'), $Message
    Write-Host $line -ForegroundColor $Color
    Add-WpText $script:WpLogFile $line
}

$state = $null
$script:finished = $false
$script:stop = ''           # '' | cancelled | superseded

function Save-State {
    $state['heartbeat'] = Get-WpEpoch
    # If the dashboard started another job meanwhile, that job owns the file now.
    $s = Read-WpJson $script:WpStatusFile
    if ($s -and $s.jobId -and $s.jobId -ne $JobId) { $script:stop = 'superseded'; return }
    Write-WpJson $script:WpStatusFile $state
}

function Complete-State {
    param([string]$Phase, [string]$Message)
    $state['isRunning'] = $false; $state['phase'] = $Phase; $state['pid'] = $null
    $state['currentPackage'] = $null; $state['currentId'] = $null; $state['step'] = ''
    if ($Phase -eq 'done') { $state['progressPercent'] = 100 }
    $state['endedAt'] = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $state['message'] = $Message
    Save-State
    $script:finished = $true
}

# Called about once per second while winget or a pause is running.
$script:tickCount = 0
function Invoke-Tick {
    $script:tickCount++
    if (Test-WpCancelled $JobId) { $script:stop = 'cancelled'; return 'cancel' }
    if ($script:tickCount % 3 -eq 0) {
        Save-State
        if ($script:stop) { return 'cancel' }
    }
}

function Wait-Busy {
    param([int]$Seconds)
    for ($i = 0; $i -lt $Seconds; $i++) {
        Start-Sleep -Seconds 1
        if ((Invoke-Tick) -eq 'cancel') { return }
    }
}

function Get-StillPending {
    # True when winget still lists this package as upgradable.
    param([string]$Id)
    $r = Invoke-WpProcess -File $winget -Arguments "list --id `"$Id`" --exact --upgrade-available --details --accept-source-agreements --disable-interactivity" -TimeoutSec 60 -OnTick { Invoke-Tick }
    return [bool](@(ConvertFrom-WpDetails $r.Output) | Where-Object { $_.id -eq $Id })
}

function Save-Override {
    param([string]$Id, [string]$Value)
    $map = [ordered]@{}
    $old = Read-WpJson $script:WpOverridesFile
    if ($old) { foreach ($p in $old.PSObject.Properties) { $map[$p.Name] = $p.Value } }
    $map[$Id] = $Value
    Write-WpJson $script:WpOverridesFile $map
}

function Update-Package {
    param($Pkg)
    $id = "$($Pkg.id)"
    $attempt = 0; $waits = 0; $refreshed = $false; $standard = $false
    $src = ''
    if ("$($Pkg.source)" -and (Test-WpSourceName "$($Pkg.source)")) { $src = "--source $($Pkg.source) " }

    while ($true) {
        $attempt++
        $mode = if ($standard) { '--force' } else { '--silent' }
        $arguments = "upgrade --id `"$id`" --exact $src$mode --include-unknown --accept-package-agreements --accept-source-agreements --disable-interactivity"

        $script:pkgClock = [Diagnostics.Stopwatch]::StartNew()
        $script:pkgStage = 'Preparing'
        $script:pkgDir = Join-Path $env:TEMP "WinGet\$id*"
        $script:lastNote = 0

        $onLine = {
            param($line)
            if ($line -match 'https?://') { $script:pkgStage = 'Downloading' }
            elseif ($script:pkgStage -eq 'Downloading') { $script:pkgStage = 'Installing' }
            $state['step'] = $script:pkgStage
            Write-Log "    $line"
        }
        $onTick = {
            $sec = [int]$script:pkgClock.Elapsed.TotalSeconds
            $text = $script:pkgStage
            if ($script:pkgStage -eq 'Downloading') {
                try {
                    $mb = (Get-ChildItem -Path $script:pkgDir -Recurse -File -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum / 1MB
                    if ($mb -gt 0) { $text = 'Downloading {0:N0} MB' -f $mb }
                } catch {}
            }
            $state['step'] = '{0} ({1}:{2:00})' -f $text, [math]::Floor($sec / 60), ($sec % 60)
            # Keep the window visibly alive during long silent installs.
            if ($sec - $script:lastNote -ge 15) { $script:lastNote = $sec; Write-Log "    ... $($state['step'])" DarkGray }
            Invoke-Tick
        }

        $run = Invoke-WpProcess -File $winget -Arguments $arguments -TimeoutSec $PackageTimeoutSec -OnLine $onLine -OnTick $onTick

        if ($run.Cancelled) { return @{ status = 'cancelled'; exitCode = $null; message = 'Stopped by you.' } }
        if ($run.TimedOut) { return @{ status = 'failed'; exitCode = $null; message = "Stopped after $([int]($PackageTimeoutSec / 60)) minutes without finishing. Update this app manually." } }
        if ($run.StartError) { return @{ status = 'failed'; exitCode = $null; message = "winget could not be started: $($run.StartError)" } }

        $code = $run.ExitCode
        $o = Get-WpOutcome $code $run.Output

        if ($o.action -eq 'wait' -and $waits -lt 4) {
            $waits++
            Write-Log "    Another installation is running. Waiting $RetryWaitSec s (try $waits of 4)..." Yellow
            $state['step'] = 'Waiting for another installation'
            Wait-Busy $RetryWaitSec
            if ($script:stop) { return @{ status = 'cancelled'; exitCode = $code; message = 'Stopped by you.' } }
            continue
        }
        if ($o.action -eq 'refresh' -and -not $refreshed) {
            $refreshed = $true
            Write-Log '    Refreshing the winget catalogue and trying again...' Yellow
            [void](Invoke-WpProcess -File $winget -Arguments 'source update --disable-interactivity' -TimeoutSec 120 -OnTick { Invoke-Tick })
            if ($script:stop) { return @{ status = 'cancelled'; exitCode = $code; message = 'Stopped by you.' } }
            continue
        }
        if ($o.action -eq 'retry' -and -not $standard) {
            $standard = $true
            Write-Log "    Failed with $(Get-WpHex $code). Trying once more in standard mode..." Yellow
            Wait-Busy ([math]::Min(5, $RetryWaitSec))
            if ($script:stop) { return @{ status = 'cancelled'; exitCode = $code; message = 'Stopped by you.' } }
            continue
        }

        $status = $o.status; $message = $o.message
        $hex = Get-WpHex $code

        if ($status -eq 'uptodate' -and (Get-StillPending $id)) {
            # winget found an update it cannot apply (e.g. a different installer type).
            $status = 'failed'
            $why = @($run.Output | Where-Object { $_ -notmatch '^Found ' }) | Select-Object -Last 1
            $message = "winget cannot apply this update in place. $why Uninstall the app, then install the new version.".Replace('  ', ' ')
        } elseif ($status -eq 'success' -and (Get-StillPending $id)) {
            $status = 'unverified'
            $message = 'The installer finished, but Windows still reports the old version. Restart the app (or the PC) and scan again.'
        } elseif ($status -eq 'failed' -and -not $message) {
            $message = Get-WpErrorText $hex
            if (-not $message) { $message = (@($run.Output) | Select-Object -Last 1) }
            if (-not $message) { $message = 'Unknown error.' }
        }
        if ($status -eq 'failed') { $message = "$message ($hex)" }
        if ($status -eq 'needs-user')  { Save-Override $id 'user' }
        if ($status -eq 'needs-admin') { Save-Override $id 'admin' }
        return @{ status = $status; exitCode = $code; message = $message }
    }
}

# ------------------------------------------------------------------------ main
try {
    if (-not $JobId -and $Target) {
        $cur = Read-WpJson $script:WpStatusFile
        if (Test-WpStatusAlive $cur) { Write-Host 'An update is already running.' -ForegroundColor Yellow; if (-not $NoPause) { Wait-WpClose 10 }; exit 2 }
        $found = @(Resolve-WpTarget $Target)
        if (-not $found.Count) { Write-Host "Nothing to update for '$Target'. Scan for updates first." -ForegroundColor Yellow; if (-not $NoPause) { Wait-WpClose 10 }; exit 0 }
        $JobId = New-WpJob $found (Test-WpAdmin)
    }

    $job = Read-WpJson $script:WpJobFile
    if (-not $job -or $job.jobId -ne $JobId) { throw 'This update request is out of date. Start the update again from the dashboard.' }
    if (Test-WpCancelled $JobId) { Write-Host 'This update was cancelled.' -ForegroundColor Yellow; Stop-WpJob $JobId 'cancelled' 'Cancelled.'; exit 0 }

    $isAdmin = Test-WpAdmin
    $packages = @($job.packages | Where-Object { $_ -and (Test-WpPackageId "$($_.id)") })

    $state = New-WpStatus -JobId $JobId -AsAdmin $isAdmin -Total $packages.Count
    $state['isRunning'] = $true; $state['phase'] = 'running'; $state['pid'] = $PID
    $state['startedAt'] = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); $state['startedEpoch'] = Get-WpEpoch
    $state['message'] = 'Updating packages...'
    Save-State
    if ($script:stop) { exit 0 }
    Write-WpDebug "worker started: job $JobId, $($packages.Count) package(s), admin=$isAdmin"

    Write-Host '====================================================================' -ForegroundColor Cyan
    Write-Host "  WINGET PULSE - updating $($packages.Count) package(s)$(if ($isAdmin) { ' as administrator' })" -ForegroundColor Cyan
    Write-Host '  Keep this window open. Progress is also shown in the dashboard.' -ForegroundColor Cyan
    Write-Host '====================================================================' -ForegroundColor Cyan

    if ($job.asAdmin -and -not $isAdmin) { throw 'Administrator rights were not granted.' }
    $winget = Resolve-WpWinget
    if (-not $winget) { throw "winget is not available for $env:USERNAME. Install or update 'App Installer' from the Microsoft Store." }
    Write-Log "Using winget $($script:WpWingetVersion)" DarkGray

    $results = New-Object System.Collections.ArrayList
    $n = 0
    foreach ($pkg in $packages) {
        $n++
        $name = if ($pkg.name) { "$($pkg.name)" } else { "$($pkg.id)" }
        $state['currentPackage'] = $name; $state['currentId'] = "$($pkg.id)"; $state['step'] = 'Preparing'
        $state['progressPercent'] = [int][math]::Floor((($n - 1) / $packages.Count) * 100)
        Save-State
        if (Test-WpCancelled $JobId) { $script:stop = 'cancelled' }
        if ($script:stop) { break }

        Write-Log "[$n/$($packages.Count)] Upgrading: $name ($($pkg.id))" Yellow
        $clock = [Diagnostics.Stopwatch]::StartNew()
        try { $r = Update-Package $pkg }
        catch { $r = @{ status = 'failed'; exitCode = $null; message = $_.Exception.Message } }

        switch ($r.status) {
            'success'    { Write-Log "--> SUCCESS: $name - $($r.message)" Green }
            'reboot'     { Write-Log "--> SUCCESS: $name - $($r.message)" Green }
            'uptodate'   { Write-Log "--> INFO: $name - $($r.message)" Cyan }
            'unverified' { Write-Log "--> INFO: $name - $($r.message)" Cyan }
            'cancelled'  { Write-Log "--> CANCELLED: $name - $($r.message)" Yellow }
            default      { Write-Log "--> FAILED: $name - $($r.message)" Red }
        }
        [void]$results.Add([ordered]@{
            id = "$($pkg.id)"; name = $name; status = $r.status; ok = ($r.status -in 'success', 'reboot', 'uptodate', 'unverified')
            exitCode = $r.exitCode; message = "$($r.message)"; seconds = [int]$clock.Elapsed.TotalSeconds })
        $state['results'] = @($results.ToArray())
        $state['completed'] = $n
        $state['progressPercent'] = [int][math]::Floor(($n / $packages.Count) * 100)
        Save-State
        if ($script:stop) { break }
    }

    $ok   = @($results | Where-Object { $_.ok }).Count
    $same = @($results | Where-Object { $_.status -eq 'uptodate' }).Count
    $bad  = $results.Count - $ok
    $sum  = New-Object System.Collections.ArrayList
    if ($ok - $same -or -not $same) { [void]$sum.Add("$($ok - $same) updated") }
    if ($same) { [void]$sum.Add("$same already up to date") }
    if ($bad) { [void]$sum.Add("$bad need attention") }
    $sum = $sum -join ', '
    Write-Host ''
    if ($script:stop -eq 'superseded') {
        Write-Host 'A newer update was started, so this one stopped.' -ForegroundColor Yellow
        $script:finished = $true
    } elseif ($script:stop -eq 'cancelled') {
        Write-Log "=== Cancelled: $ok done, $($packages.Count - $ok) not updated ===" Yellow
        Complete-State 'cancelled' "Cancelled. $ok done, $($packages.Count - $ok) not updated."
    } else {
        Write-Log "=== Finished: $sum ===" $(if ($bad) { 'Yellow' } else { 'Green' })
        foreach ($x in $results) { if (-not $x.ok) { Write-Host ("    {0}: {1}" -f $x.name, $x.message) -ForegroundColor Red } }
        Complete-State 'done' "$sum."
    }
    Write-WpDebug "worker finished: job $JobId ok=$ok bad=$bad stop=$($script:stop)"
} catch {
    $msg = $_.Exception.Message
    Write-WpDebug "worker error: $msg at line $($_.InvocationInfo.ScriptLineNumber)"
    Write-Host ''
    try { Write-Log "--> FAILED: $msg" Red } catch { Write-Host $msg -ForegroundColor Red }
    if ($state) { try { Complete-State 'error' $msg } catch {} } elseif ($JobId) { Stop-WpJob $JobId 'error' $msg }
    $script:finished = $true
} finally {
    # Also reached on Ctrl+C.
    if ($state -and -not $script:finished) { try { Complete-State 'cancelled' 'The update window was closed before it finished.' } catch {} }
}
if (-not $NoPause) { Wait-WpClose 20 }
