# common.ps1 - helpers shared by every Winget Pulse script. Dot-source this file.
# Keep this file ASCII only: Windows PowerShell 5.1 reads BOM-less scripts as ANSI.

$script:WpScripts = $PSScriptRoot
$script:WpRoot    = Split-Path $PSScriptRoot -Parent
# The two WINGET_PULSE_* variables only exist so the test suite can sandbox itself.
$script:WpRuntime = if ($env:WINGET_PULSE_RUNTIME) { $env:WINGET_PULSE_RUNTIME } else { Join-Path $script:WpRoot 'runtime' }

$script:WpStatusFile    = Join-Path $script:WpRuntime 'status.json'
$script:WpJobFile       = Join-Path $script:WpRuntime 'job.json'
$script:WpCancelFile    = Join-Path $script:WpRuntime 'cancel.json'
$script:WpScanFile      = Join-Path $script:WpRuntime 'scan.json'
$script:WpCacheFile     = Join-Path $script:WpRuntime 'cache_updates.json'
$script:WpOverridesFile = Join-Path $script:WpRuntime 'overrides.json'
$script:WpLogFile       = Join-Path $script:WpRuntime 'stream.log'
$script:WpDebugFile     = Join-Path $script:WpRuntime 'debug.log'

# Liveness limits in seconds. api.php uses the same numbers.
$script:WpLaunchLimit    = 45    # launcher must report in
$script:WpUacLimit       = 180   # user must answer the UAC prompt
$script:WpHeartbeatLimit = 45    # a running worker must refresh its heartbeat
$script:WpScanLimit      = 200   # a scan must finish

# Packages that host this dashboard. Updating them in a bulk run would stop the
# web server/PHP in the middle of the run, so they are only updated on request.
$script:WpHostPackages = '^Wampserver\.'

if (-not (Test-Path -LiteralPath $script:WpRuntime)) {
    New-Item -ItemType Directory -Path $script:WpRuntime -Force | Out-Null
}

# ---------------------------------------------------------------- time / files

function Get-WpEpoch { [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }

function Write-WpJson {
    param([string]$Path, $Data)
    $json = $Data | ConvertTo-Json -Depth 8
    $enc  = New-Object System.Text.UTF8Encoding($false)
    $tmp  = "$Path.$PID.tmp"
    for ($i = 0; $i -lt 20; $i++) {
        try {
            [IO.File]::WriteAllText($tmp, $json, $enc)
            if ([IO.File]::Exists($Path)) { [IO.File]::Replace($tmp, $Path, [NullString]::Value) }
            else { [IO.File]::Move($tmp, $Path) }
            return
        } catch { Start-Sleep -Milliseconds 50 }
    }
    # Last resort: in-place write. Readers retry on a half-written file.
    try { [IO.File]::WriteAllText($Path, $json, $enc) } catch {}
    try { [IO.File]::Delete($tmp) } catch {}
}

function Read-WpText {
    param([string]$Path)
    $fs = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]'ReadWrite, Delete'))
    try {
        $sr = New-Object IO.StreamReader($fs, [Text.Encoding]::UTF8)
        return $sr.ReadToEnd()
    } finally { $fs.Dispose() }
}

function Read-WpJson {
    param([string]$Path)
    for ($i = 0; $i -lt 6; $i++) {
        try {
            if ([IO.File]::Exists($Path)) {
                $text = Read-WpText $Path
                if ($text.Trim()) { return ($text | ConvertFrom-Json -ErrorAction Stop) }
            } elseif ($i -ge 1) { return $null }
        } catch {}
        Start-Sleep -Milliseconds 40
    }
    return $null
}

function Add-WpText {
    param([string]$Path, [string]$Text)
    $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($Text + "`r`n")
    for ($i = 0; $i -lt 10; $i++) {
        try {
            $fs = New-Object IO.FileStream($Path, [IO.FileMode]::Append, [IO.FileAccess]::Write, ([IO.FileShare]'ReadWrite, Delete'))
            try { $fs.Write($bytes, 0, $bytes.Length) } finally { $fs.Dispose() }
            return
        } catch { Start-Sleep -Milliseconds 30 }
    }
}

function Write-WpDebug {
    param([string]$Message)
    try {
        $f = New-Object IO.FileInfo($script:WpDebugFile)
        if ($f.Exists -and $f.Length -gt 262144) { $f.Delete() }
    } catch {}
    Add-WpText $script:WpDebugFile ("[{0}] pid={1} session={2} {3}" -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $PID, (Get-WpSessionId), $Message)
}

# ------------------------------------------------------------------- identity

function Get-WpSessionId { [Diagnostics.Process]::GetCurrentProcess().SessionId }

function Test-WpAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Test-WpPackageId {
    param([string]$Id)
    return ($Id -match '^[\p{L}\p{N}][\p{L}\p{N}.+_\-]{0,127}\z')
}

function Test-WpSourceName {
    param([string]$Source)
    return ($Source -match '^[A-Za-z0-9][A-Za-z0-9._\-]{0,63}\z')
}

# -------------------------------------------------------------------- processes

# Runs a console program, streams its output line by line and waits for THAT
# process only. Start-Process -Wait must not be used here: it also waits for
# every child process, so an installer that starts its app would block forever.
function Invoke-WpProcess {
    param(
        [string]$File,
        [string]$Arguments,
        [int]$TimeoutSec = 120,
        [scriptblock]$OnLine,
        [scriptblock]$OnTick      # return 'cancel' to stop
    )
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $File
    $psi.Arguments = $Arguments
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8

    $result = [pscustomobject]@{ ExitCode = $null; Output = @(); TimedOut = $false; Cancelled = $false; StartError = $null }
    $lines = New-Object System.Collections.Generic.List[string]
    try {
        $p = [Diagnostics.Process]::Start($psi)
    } catch {
        $inner = $_.Exception
        while ($inner.InnerException) { $inner = $inner.InnerException }
        $result.StartError = $inner.Message
        return $result
    }

    $readers = @($p.StandardOutput, $p.StandardError)
    $tasks   = @($p.StandardOutput.ReadLineAsync(), $p.StandardError.ReadLineAsync())
    $open    = @($true, $true)
    $clock   = [Diagnostics.Stopwatch]::StartNew()
    $tick    = [Diagnostics.Stopwatch]::StartNew()
    $drain   = $null

    while ($true) {
        $got = $false
        for ($i = 0; $i -lt 2; $i++) {
            while ($open[$i] -and $tasks[$i].IsCompleted) {
                $line = $null
                try { $line = $tasks[$i].Result } catch { $open[$i] = $false; break }
                if ($null -eq $line) { $open[$i] = $false; break }
                $got = $true
                $clean = ($line -replace "$([char]27)\[[0-9;?]*[A-Za-z]", '').TrimEnd()
                if ($clean.Trim() -and $clean -notmatch '^\s*[-\\|/]\s*$') {
                    $lines.Add($clean)
                    if ($OnLine) { & $OnLine $clean | Out-Null }
                }
                $tasks[$i] = $readers[$i].ReadLineAsync()
            }
        }

        if ($p.HasExited) {
            if (-not $drain) { $drain = [Diagnostics.Stopwatch]::StartNew() }
            # A grandchild may keep the pipe open, so never wait long for EOF.
            if ((-not $open[0] -and -not $open[1]) -or $drain.ElapsedMilliseconds -gt 1500) { break }
        } else {
            if ($OnTick -and $tick.ElapsedMilliseconds -ge 1000) {
                $tick.Restart()
                if ((& $OnTick) -eq 'cancel') {
                    $result.Cancelled = $true
                    try { $p.Kill() } catch {}
                    $null = $p.WaitForExit(5000)
                    break
                }
            }
            if ($clock.Elapsed.TotalSeconds -gt $TimeoutSec) {
                $result.TimedOut = $true
                # The whole tree: a hidden installer dialog would block every later package.
                try { & "$env:SystemRoot\System32\taskkill.exe" /PID $p.Id /T /F 2>&1 | Out-Null } catch {}
                $null = $p.WaitForExit(5000)
                break
            }
        }
        if (-not $got) { Start-Sleep -Milliseconds 60 }
    }

    try { if ($p.HasExited) { $result.ExitCode = $p.ExitCode } } catch {}
    $result.Output = $lines.ToArray()
    return $result
}

# Finds a winget.exe that really starts. Get-Command alone is not enough: the
# SYSTEM account can see a user's alias but is not allowed to run it.
function Resolve-WpWinget {
    if ($script:WpWinget) { return $script:WpWinget }
    $candidates = New-Object System.Collections.Generic.List[string]
    if ($env:WINGET_PULSE_WINGET) { $candidates.Add($env:WINGET_PULSE_WINGET) }
    else {
        if ($env:LOCALAPPDATA) { $candidates.Add((Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\winget.exe')) }
        Get-Command winget.exe -CommandType Application -ErrorAction SilentlyContinue | ForEach-Object { $candidates.Add($_.Source) }
        try {
            Get-AppxPackage -Name Microsoft.DesktopAppInstaller -ErrorAction Stop | Sort-Object { [version]$_.Version } -Descending |
                ForEach-Object { $candidates.Add((Join-Path $_.InstallLocation 'winget.exe')) }
        } catch {}
    }
    foreach ($c in $candidates) {
        if (-not (Test-Path -LiteralPath $c)) { continue }
        $r = Invoke-WpProcess -File $c -Arguments '--version' -TimeoutSec 30
        if ($r.ExitCode -eq 0 -and $r.Output.Count) {
            $script:WpWinget = $c
            $script:WpWingetVersion = $r.Output[-1].Trim()
            return $c
        }
    }
    return $null
}

# ---------------------------------------------------------------- winget output

function New-WpPackage {
    param($Name, $Id, $Current, $Available, $Source, $Scope, $Explicit)
    [pscustomobject]@{ name = $Name; id = $Id; currentVersion = $Current; availableVersion = $Available; source = $Source; scope = $Scope; requiresExplicit = [bool]$Explicit }
}

# Parses `winget list --upgrade-available --details`. Only line shapes and the
# untranslated "ARP\User", "ARP\Machine", "MSIX\" identifiers are relied on, so
# this also works on non-English Windows.
function ConvertFrom-WpDetails {
    param([string[]]$Lines)
    $items = New-Object System.Collections.ArrayList
    $cur = $null
    $explicit = $false
    foreach ($raw in $Lines) {
        $line = "$raw".TrimEnd()
        if (-not $line.Trim()) { continue }
        if ($line -match '^\(\d+/\d+\)\s+(?<name>\S.*?)\s+\[(?<id>[^\[\]\s]+)\]$' -or
            ($null -eq $cur -and $line -match '^(?<name>\S.*?)\s+\[(?<id>[^\[\]\s]+)\]$')) {
            $cur = New-WpPackage $Matches['name'] $Matches['id'] '' '' '' 'unknown' $explicit
            [void]$items.Add($cur)
            continue
        }
        if ($line -match 'require explicit targeting') { $explicit = $true; continue }
        if ($null -eq $cur) { continue }
        if ($line -match '^\s+(?<src>\S+)\s+\[(?<ver>[^\]]+)\]$') {
            if (-not $cur.availableVersion) { $cur.source = $Matches['src']; $cur.availableVersion = $Matches['ver'].Trim() }
            continue
        }
        if ($line -match '^\S[^:]*:\s+(?<val>.+)$') {
            $val = $Matches['val'].Trim()
            if (-not $cur.currentVersion) { $cur.currentVersion = $val }
            if ($val -match '^ARP\\(User|Machine)\\') { $cur.scope = $Matches[1].ToLower() }
            elseif ($val -match '^MSIX\\') { $cur.scope = 'msix' }
        }
    }
    return @($items | Where-Object { $_.availableVersion -and (Test-WpPackageId $_.id) })
}

function Get-WpCharWidth {
    param([char]$Char)
    $c = [int]$Char
    if (($c -ge 0x1100 -and $c -le 0x115F) -or ($c -ge 0x2E80 -and $c -le 0xA4CF) -or ($c -ge 0xAC00 -and $c -le 0xD7A3) -or
        ($c -ge 0xF900 -and $c -le 0xFAFF) -or ($c -ge 0xFE30 -and $c -le 0xFE6F) -or ($c -ge 0xFF00 -and $c -le 0xFF60) -or ($c -ge 0xFFE0 -and $c -le 0xFFE6)) { return 2 }
    return 1
}

# Parses the classic winget table by column position (used when winget is too
# old for --details). Splitting on "two or more spaces" loses the widest row of
# every column, because winget puts only one space after it.
function ConvertFrom-WpTable {
    param([string[]]$Lines)
    $items = New-Object System.Collections.ArrayList
    $starts = $null
    $explicit = $false
    $prev = ''
    foreach ($raw in $Lines) {
        $line = "$raw".TrimEnd()
        if ($line -match '^-{10,}$') {
            $m = [regex]::Matches($prev, '\S+')
            $starts = if ($m.Count -ge 4 -and $m.Count -le 5) { @($m | ForEach-Object { $_.Index }) } else { $null }
        } elseif ($line -match 'require explicit targeting') { $explicit = $true; $starts = $null }
        elseif (-not $line.Trim()) { $starts = $null }
        elseif ($starts) {
            $cells = New-Object string[] $starts.Count
            $col = 0
            foreach ($ch in $line.ToCharArray()) {
                $k = $starts.Count - 1
                while ($k -gt 0 -and $col -lt $starts[$k]) { $k-- }
                $cells[$k] += $ch
                $col += Get-WpCharWidth $ch
            }
            $cells = @($cells | ForEach-Object { "$_".Trim() })
            if ($cells[3] -and (Test-WpPackageId $cells[1])) {
                $src = if ($cells.Count -ge 5) { $cells[4] } else { '' }
                [void]$items.Add((New-WpPackage $cells[0] $cells[1] $cells[2] $cells[3] $src 'unknown' $explicit))
            }
        }
        $prev = $line
    }
    return @($items)
}

# ------------------------------------------------------------- winget exit codes

function Get-WpHex { param($Code) '0x{0:x8}' -f [int]$Code }

function Get-WpErrorText {
    param([string]$Hex)
    $wg = Resolve-WpWinget
    if (-not $wg) { return '' }
    $r = Invoke-WpProcess -File $wg -Arguments "error --input $Hex" -TimeoutSec 20
    $t = @($r.Output | Where-Object { $_ -notmatch '^\s*0x' })
    if ($r.ExitCode -eq 0 -and $t.Count) { return $t[0].Trim() }
    return ''
}

# Decides what one winget exit code means and what to do about it.
#   status : success | reboot | uptodate | failed | inuse | cancelled | needs-admin | needs-user
#   action : none | retry | wait | refresh
function Get-WpOutcome {
    param($Code, [string[]]$Output)

    function o($status, $action, $message) { @{ status = $status; action = $action; message = $message } }

    if ($null -eq $Code) { return (o 'failed' 'none' 'winget could not be started.') }
    $hex = Get-WpHex $Code

    # winget wraps the real installer code: "Installer failed with exit code: 1618".
    # The wording is translated, so any trailing ": <number>" is accepted.
    $inst = $null
    foreach ($l in $Output) {
        if ($l -match '://') { continue }
        if ($l -match ':\s*(?:0x(?<h>[0-9a-fA-F]{1,8})|(?<d>-?\d{1,10}))\s*$') {
            if ($Matches['h']) { $inst = [Convert]::ToInt64($Matches['h'], 16) } else { $inst = [int64]$Matches['d'] }
        }
    }

    switch ($hex) {
        '0x00000000' { return (o 'success' 'none' 'Updated successfully.') }
        '0x8a15002b' { return (o 'uptodate' 'none' 'Already up to date.') }
        '0x8a150061' { return (o 'uptodate' 'none' 'Already up to date.') }
        '0x8a15010d' { return (o 'uptodate' 'none' 'Already up to date.') }
        '0x8a15010e' { return (o 'uptodate' 'none' 'A newer version is already installed.') }
        '0x8a150109' { return (o 'reboot' 'none' 'Updated. Restart the PC to finish.') }
        '0x8a15010b' { return (o 'reboot' 'none' 'Updated. The PC is going to restart.') }
        '0x8a15010a' { return (o 'failed' 'none' 'Restart the PC first, then update again.') }
        '0x8a150101' { return (o 'inuse' 'none' 'The app is open. Close it and update again.') }
        '0x8a150103' { return (o 'inuse' 'none' 'Files are in use. Close the app and update again.') }
        '0x8a150111' { return (o 'inuse' 'none' 'Another program is using this app. Close it and update again.') }
        '0x80073d02' { return (o 'inuse' 'none' 'The app is open. Close it and update again.') }
        '0x8a150102' { return (o 'failed' 'wait' 'Another installation is still running.') }
        '0x8a150011' { return (o 'failed' 'refresh' 'Download does not match the publisher''s checksum. The vendor probably just released a new build; try again later.') }
        '0x8a15010c' { return (o 'cancelled' 'none' 'The installer was cancelled.') }
        '0x800704c7' { return (o 'cancelled' 'none' 'The Windows permission prompt was cancelled.') }
        '0x8a150056' { return (o 'needs-user' 'none' 'This installer refuses to run as administrator. It was moved to Normal apps; update it there.') }
        '0x8a150019' { return (o 'needs-admin' 'none' 'Needs administrator rights. It was moved to Admin apps; update it there.') }
        '0x800702e4' { return (o 'needs-admin' 'none' 'Needs administrator rights. It was moved to Admin apps; update it there.') }
        '0x8a150010' { return (o 'failed' 'none' 'No installer is available for this PC (architecture, language or scope).') }
        '0x8a150014' { return (o 'failed' 'refresh' 'winget could not find this package.') }
        '0x8a150016' { return (o 'failed' 'none' 'Several installed packages match this ID; update it manually.') }
        '0x8a150105' { return (o 'failed' 'none' 'Not enough disk space.') }
        '0x8a150107' { return (o 'failed' 'retry' 'No internet connection.') }
        '0x8a150008' { return (o 'failed' 'retry' 'Download failed. Check the internet connection and try again.') }
        '0x8a15010f' { return (o 'failed' 'none' 'Blocked by a policy on this PC.') }
        '0x8a150114' { return (o 'failed' 'none' 'This installer cannot upgrade in place. Uninstall the app, then install the new version.') }
        '0x8a150113' { return (o 'failed' 'none' 'This Windows version is not supported by the new release.') }
    }

    if ($null -ne $inst) {
        switch ($inst) {
            3010 { return (o 'reboot' 'none' 'Updated. Restart the PC to finish.') }
            1641 { return (o 'reboot' 'none' 'Updated. The PC is going to restart.') }
            1618 { return (o 'failed' 'wait' 'Another installation is still running.') }
            1602 { return (o 'cancelled' 'none' 'The installer was cancelled.') }
            1223 { return (o 'cancelled' 'none' 'The Windows permission prompt was cancelled.') }
            740  { return (o 'needs-admin' 'none' 'Needs administrator rights. It was moved to Admin apps; update it there.') }
            5    { return (o 'failed' 'retry' 'The installer was denied access (code 5). Close the app and try again.') }
            1632 { return (o 'failed' 'retry' 'Windows Installer could not use the TEMP folder (code 1632).') }
            1603 { return (o 'failed' 'retry' 'The installer failed (code 1603). Close the app, or restart the PC, and try again.') }
            1605 { return (o 'failed' 'none' 'Windows thinks this app is not installed (code 1605). Reinstall it once.') }
            1612 { return (o 'failed' 'none' 'The old installer file is missing (code 1612). Uninstall the app, then install the new version.') }
            1625 { return (o 'failed' 'none' 'Blocked by a policy on this PC (code 1625).') }
        }
        if ($inst -ne 0) { return (o 'failed' 'retry' "The app's own installer failed with code $inst.") }
    }
    return (o 'failed' 'retry' '')
}

# ---------------------------------------------------------------- status / jobs

# Same rule as effective_status() in api.php.
function Test-WpStatusAlive {
    param($Status)
    if (-not $Status -or -not $Status.isRunning) { return $false }
    $now = Get-WpEpoch
    if ($Status.phase -eq 'launching' -or $Status.phase -eq 'awaiting-uac') { return ([int64]$Status.deadline -ge $now) }
    return (($now - [int64]$Status.heartbeat) -le $script:WpHeartbeatLimit)
}

function Get-WpStaleMessage {
    param($Status)
    switch ("$($Status.phase)") {
        'launching'    { return 'The update window could not be opened. See runtime\debug.log.' }
        'awaiting-uac' { return 'The Windows permission prompt was not answered, so nothing was updated.' }
        default        { return 'The update window was closed before it finished.' }
    }
}

function New-WpStatus {
    param([string]$JobId = '', [bool]$AsAdmin = $false, [int]$Total = 0)
    [ordered]@{
        jobId = $JobId; isRunning = $false; phase = 'idle'; pid = $null; asAdmin = $AsAdmin
        currentPackage = $null; currentId = $null; step = ''; progressPercent = 0; completed = 0; total = $Total
        results = @(); startedAt = $null; startedEpoch = 0; endedAt = $null; heartbeat = 0; deadline = 0; message = ''
    }
}

# Changes a few status fields, but only while this job still owns the status file.
function Update-WpStatus {
    param([string]$JobId, [hashtable]$Set)
    $s = Read-WpJson $script:WpStatusFile
    if ($s -and $s.jobId -and $s.jobId -ne $JobId) { return $false }
    $new = New-WpStatus -JobId $JobId
    if ($s) { foreach ($p in $s.PSObject.Properties) { if ($new.Contains($p.Name)) { $new[$p.Name] = $p.Value } } }
    $new['results'] = @($new['results'] | Where-Object { $_ })
    foreach ($k in $Set.Keys) { $new[$k] = $Set[$k] }
    Write-WpJson $script:WpStatusFile $new
    return $true
}

function Stop-WpJob {
    param([string]$JobId, [string]$Phase, [string]$Message)
    [void](Update-WpStatus $JobId @{
        isRunning = $false; phase = $Phase; pid = $null; currentPackage = $null; currentId = $null; step = ''
        endedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); message = $Message })
}

function Test-WpCancelled {
    param([string]$JobId)
    if (-not [IO.File]::Exists($script:WpCancelFile)) { return $false }
    $c = Read-WpJson $script:WpCancelFile
    return [bool]($c -and $c.jobId -eq $JobId)
}

# Turns ALL_USER / ALL_ADMIN / ALL / "id1,id2" into packages from the last scan.
function Resolve-WpTarget {
    param([string]$Target)
    $cache = Read-WpJson $script:WpCacheFile
    $all = @(); if ($cache) { $all = @($cache.updates | Where-Object { $_ }) }
    switch ($Target) {
        'ALL_USER'  { return @($all | Where-Object { -not $_.requiresAdmin -and -not $_.manualOnly }) }
        'ALL_ADMIN' { return @($all | Where-Object { $_.requiresAdmin -and -not $_.manualOnly }) }
        'ALL'       { return @($all | Where-Object { -not $_.manualOnly }) }
    }
    $out = @()
    foreach ($id in ($Target.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
        if (-not (Test-WpPackageId $id)) { continue }
        $hit = @($all | Where-Object { $_.id -eq $id }) | Select-Object -First 1
        if ($hit) { $out += $hit } else { $out += [pscustomobject]@{ id = $id; name = $id; source = ''; requiresAdmin = $true } }
    }
    return $out
}

# Writes job.json + the first status.json. Returns the job id.
function New-WpJob {
    param([object[]]$Packages, [bool]$AsAdmin)
    $id = [guid]::NewGuid().ToString('N').Substring(0, 16)
    $list = @($Packages | ForEach-Object { [ordered]@{ id = "$($_.id)"; name = "$($_.name)"; source = "$($_.source)" } })
    Write-WpJson $script:WpJobFile ([ordered]@{ jobId = $id; asAdmin = $AsAdmin; createdEpoch = (Get-WpEpoch); packages = $list })
    try { [IO.File]::Delete($script:WpCancelFile) } catch {}
    try { [IO.File]::WriteAllText($script:WpLogFile, '') } catch {}
    Add-WpText $script:WpLogFile ("=== Update requested: {0} package(s){1} ===" -f $list.Count, $(if ($AsAdmin) { ', administrator' } else { '' }))
    $s = New-WpStatus -JobId $id -AsAdmin $AsAdmin -Total $list.Count
    $s['isRunning'] = $true; $s['phase'] = 'launching'; $s['currentPackage'] = 'Opening the update window...'
    $s['startedAt'] = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); $s['startedEpoch'] = Get-WpEpoch
    $s['deadline'] = (Get-WpEpoch) + $script:WpLaunchLimit
    Write-WpJson $script:WpStatusFile $s
    return $id
}

# ------------------------------------------------------- windows on the desktop

# Builds the command that shows a script in a classic console window.
# conhost.exe is started explicitly so the window never lives inside Windows
# Terminal, which winget may be updating (and closing) at that moment.
function Get-WpConsoleCommand {
    param([string]$Script, [string]$ScriptArgs, [switch]$Hidden)
    $ps   = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $con  = Join-Path $env:SystemRoot 'System32\conhost.exe'
    $tail = "-NoProfile -ExecutionPolicy Bypass -File `"$(Join-Path $script:WpScripts $Script)`" $ScriptArgs".Trim()
    if ($Hidden) {
        if ([Environment]::OSVersion.Version.Build -ge 17763) { return @{ File = $con; Args = "--headless $ps $tail" } }
        return @{ File = $ps; Args = "-WindowStyle Hidden $tail" }
    }
    return @{ File = $con; Args = "$ps $tail" }
}

# Windows services (WAMP's Apache) live in session 0, where no window or UAC
# prompt is ever visible. From there the only supported way onto the signed-in
# user's desktop is a task that runs with that user's interactive token.
function Start-WpOnDesktop {
    param([string]$Script, [string]$ScriptArgs, [switch]$Hidden)
    $cmd = Get-WpConsoleCommand $Script $ScriptArgs -Hidden:$Hidden

    if ((Get-WpSessionId) -ne 0) {
        Write-WpDebug "start: $($cmd.File) $($cmd.Args)"
        if ($Hidden) { Start-Process -FilePath $cmd.File -ArgumentList $cmd.Args -WindowStyle Hidden }
        else { Start-Process -FilePath $cmd.File -ArgumentList $cmd.Args }
        return
    }

    $user = (Get-CimInstance Win32_ComputerSystem).UserName
    if (-not $user) {
        foreach ($e in (Get-CimInstance Win32_Process -Filter "Name='explorer.exe'")) {
            $o = Invoke-CimMethod -InputObject $e -MethodName GetOwner -ErrorAction SilentlyContinue
            if ($o -and $o.User) { $user = "$($o.Domain)\$($o.User)"; break }
        }
    }
    if (-not $user) { throw 'Nobody is signed in to the Windows desktop, so no window can be shown.' }

    $name = 'WingetPulse-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
    Write-WpDebug "session 0 -> desktop of $user via task ${name}: $($cmd.File) $($cmd.Args)"
    $a = New-ScheduledTaskAction -Execute $cmd.File -Argument $cmd.Args -WorkingDirectory $script:WpScripts
    $p = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
    $s = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -Priority 5 -ExecutionTimeLimit (New-TimeSpan -Hours 8)
    Register-ScheduledTask -TaskName $name -Action $a -Principal $p -Settings $s -Force -ErrorAction Stop | Out-Null
    try {
        Start-ScheduledTask -TaskName $name -ErrorAction Stop
        # Wait until the task engine has really started it, then drop the
        # definition. Removing a task does not stop its running process.
        for ($i = 0; $i -lt 40; $i++) {
            Start-Sleep -Milliseconds 250
            $info = Get-ScheduledTaskInfo -TaskName $name -ErrorAction SilentlyContinue
            if ((Get-ScheduledTask -TaskName $name).State -eq 'Running' -or ($info -and $info.LastRunTime -and $info.LastRunTime.Year -gt 2000 -and $info.LastTaskResult -ne 267011)) { break }
        }
    } finally {
        Unregister-ScheduledTask -TaskName $name -Confirm:$false -ErrorAction SilentlyContinue
    }
}

# Console comfort: UTF-8, title, brought to the front, and QuickEdit off (with
# QuickEdit on, one click into the window freezes the whole update).
function Initialize-WpConsole {
    param([string]$Title, [switch]$KeepOnTop)
    try { [Console]::OutputEncoding = New-Object Text.UTF8Encoding($false) } catch {}
    try { $Host.UI.RawUI.WindowTitle = $Title } catch {}
    try {
        if (-not ('WpNative' -as [type])) {
            Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices;
public static class WpNative {
  [DllImport("kernel32.dll")] static extern IntPtr GetStdHandle(int n);
  [DllImport("kernel32.dll")] static extern bool GetConsoleMode(IntPtr h, out uint m);
  [DllImport("kernel32.dll")] static extern bool SetConsoleMode(IntPtr h, uint m);
  [DllImport("kernel32.dll")] static extern IntPtr GetConsoleWindow();
  [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr h, int c);
  [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr h, IntPtr a, int x, int y, int w, int t, uint f);
  public static bool QuickEditOff() {
    IntPtr h = GetStdHandle(-10); uint m;
    if (!GetConsoleMode(h, out m)) return false;
    return SetConsoleMode(h, (m & ~0x0040u) | 0x0080u);
  }
  public static void ToFront(bool keep) {
    IntPtr h = GetConsoleWindow(); if (h == IntPtr.Zero) return;
    ShowWindow(h, 9);
    SetWindowPos(h, new IntPtr(-1), 0, 0, 0, 0, 0x0043);
    if (!keep) SetWindowPos(h, new IntPtr(-2), 0, 0, 0, 0, 0x0043);
    SetForegroundWindow(h);
  }
}
'@
        }
        [void][WpNative]::QuickEditOff()
        [WpNative]::ToFront([bool]$KeepOnTop)
    } catch {}
}

# Waits for a key or a countdown. Never blocks forever.
function Wait-WpClose {
    param([int]$Seconds = 20)
    Write-Host ''
    for ($i = $Seconds; $i -gt 0; $i--) {
        Write-Host ("`rThis window closes in {0,2} s. Press any key to close it now. " -f $i) -NoNewline -ForegroundColor DarkGray
        for ($j = 0; $j -lt 10; $j++) {
            try { if ([Console]::KeyAvailable) { [void][Console]::ReadKey($true); return } } catch {}
            Start-Sleep -Milliseconds 100
        }
    }
}
