# check_updates.ps1 - Scans for pending winget updates and writes runtime\cache_updates.json
param(
    [string]$ScanId = '',
    [switch]$Quiet
)

. "$PSScriptRoot\common.ps1"
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = New-Object Text.UTF8Encoding($false) } catch {}
if (-not $ScanId) { $ScanId = [guid]::NewGuid().ToString('N').Substring(0, 12) }

function Save-Scan {
    param([string]$State, [string]$ScanError = '')
    $old = Read-WpJson $script:WpScanFile
    $started = Get-WpEpoch
    if ($old -and $old.scanId -eq $ScanId -and $old.startedEpoch) { $started = [int64]$old.startedEpoch }
    $finished = 0
    if ($State -ne 'scanning') { $finished = Get-WpEpoch }
    Write-WpJson $script:WpScanFile ([ordered]@{ scanId = $ScanId; state = $State; startedEpoch = $started; finishedEpoch = $finished; error = $ScanError })
}

function Get-FallbackScopes {
    # Old winget without --details: ask which packages are installed per user.
    param([string]$Winget)
    $set = @{}
    $r = Invoke-WpProcess -File $Winget -Arguments 'list --scope user --accept-source-agreements --disable-interactivity' -TimeoutSec 90
    foreach ($l in $r.Output) { foreach ($w in ($l -split '\s+')) { if ($w -match '^[^\s.]+\.[^\s]+$') { $set[$w] = $true } } }
    return $set
}

try {
    Save-Scan 'scanning'

    $winget = Resolve-WpWinget
    if (-not $winget) { throw "winget is not available for $env:USERNAME. Install or update 'App Installer' from the Microsoft Store." }

    $packages = @()
    $common = '--accept-source-agreements --disable-interactivity'
    $r = Invoke-WpProcess -File $winget -Arguments "list --upgrade-available --details $common" -TimeoutSec 150
    if ($r.TimedOut) { throw 'winget did not answer within 150 seconds. Check the internet connection and scan again.' }
    $packages = @(ConvertFrom-WpDetails $r.Output)

    if (-not $packages.Count) {
        # Either nothing is pending or this winget has no --details option.
        $t = Invoke-WpProcess -File $winget -Arguments "upgrade $common" -TimeoutSec 150
        if ($t.TimedOut) { throw 'winget did not answer within 150 seconds. Check the internet connection and scan again.' }
        $packages = @(ConvertFrom-WpTable $t.Output)
        if ($packages.Count) {
            $users = Get-FallbackScopes $winget
            foreach ($p in $packages) { if ($users.ContainsKey($p.id)) { $p.scope = 'user' } else { $p.scope = 'machine' } }
        } elseif ($null -eq $t.ExitCode -or ($t.ExitCode -ne 0 -and (Get-WpHex $t.ExitCode) -notin '0x8a15002b', '0x8a150014')) {
            $hex = if ($null -eq $t.ExitCode) { 'no exit code' } else { Get-WpHex $t.ExitCode }
            $txt = @($t.Output) | Select-Object -Last 1
            throw "winget scan failed ($hex). $txt".Trim()
        }
    }

    # Corrections learned from real update runs (see update_worker.ps1).
    $learned = @{}
    $ov = Read-WpJson $script:WpOverridesFile
    if ($ov) { foreach ($p in $ov.PSObject.Properties) { $learned[$p.Name] = "$($p.Value)" } }

    $seen = @{}
    $updates = @(foreach ($p in $packages) {
        if ($seen.ContainsKey($p.id)) { continue }
        $seen[$p.id] = $true
        $admin = ($p.scope -ne 'user' -and $p.scope -ne 'msix')
        if ($learned[$p.id] -eq 'user') { $admin = $false }
        if ($learned[$p.id] -eq 'admin') { $admin = $true }
        $manual = ($p.id -match $script:WpHostPackages)
        [ordered]@{
            name = $p.name; id = $p.id; currentVersion = $p.currentVersion; availableVersion = $p.availableVersion
            source = $p.source; scope = $p.scope; requiresAdmin = [bool]$admin; requiresExplicit = [bool]$p.requiresExplicit
            manualOnly = [bool]$manual; status = 'pending'
            note = $(if ($manual) { 'Contains the web server, PHP and databases that run this dashboard. Not included in "Update All"; back up and update it on its own.' } else { '' })
        }
    })

    $user  = @($updates | Where-Object { -not $_.requiresAdmin })
    $admin = @($updates | Where-Object { $_.requiresAdmin })
    $os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue

    $data = [ordered]@{
        success = $true
        system = [ordered]@{
            osName = $(if ($os) { $os.Caption } else { [Environment]::OSVersion.VersionString })
            osVersion = $(if ($os) { $os.Version } else { [Environment]::OSVersion.Version.ToString() })
            architecture = $env:PROCESSOR_ARCHITECTURE
            machineName = $env:COMPUTERNAME
            currentUser = $env:USERNAME
            isAdmin = (Test-WpAdmin)
            wingetVersion = $script:WpWingetVersion
            lastScan = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        }
        summary = [ordered]@{ totalUpdates = $updates.Count; userUpdatesCount = $user.Count; adminUpdatesCount = $admin.Count }
        updates = $updates
        userUpdates = $user
        adminUpdates = $admin
        timestamp = (Get-Date).ToString('o')
        scanEpoch = Get-WpEpoch
    }
    Write-WpJson $script:WpCacheFile $data
    Save-Scan 'done'
    Write-WpDebug "scan ok: $($updates.Count) updates ($($user.Count) user, $($admin.Count) admin)"
    if (-not $Quiet) { $data | ConvertTo-Json -Depth 8 }
} catch {
    $msg = $_.Exception.Message
    Save-Scan 'error' $msg
    Write-WpDebug "scan failed: $msg"
    if (-not $Quiet) { [ordered]@{ success = $false; error = $msg } | ConvertTo-Json }
    exit 1
}
