# server.ps1 - Zero-dependency local web server for Winget Pulse (used when PHP is
# not installed). Same API as api.php; the shared rules live in scripts\common.ps1.
param(
    [int]$Port = 4321,
    [switch]$NoBrowser
)

. "$PSScriptRoot\scripts\common.ps1"
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = New-Object Text.UTF8Encoding($false) } catch {}

$rootDir = $PSScriptRoot
$cacheTtl = 180

$listener = New-Object System.Net.HttpListener
$prefix = "http://localhost:$Port/"
$listener.Prefixes.Add($prefix)
try { $listener.Start() }
catch {
    Write-Host "Port $Port is not available: $($_.Exception.Message)" -ForegroundColor Red
    exit 3
}

Write-Host '==========================================================' -ForegroundColor Cyan
Write-Host '       WINGET PULSE - LOCAL SERVER (Windows PowerShell)' -ForegroundColor Green
Write-Host '==========================================================' -ForegroundColor Cyan
Write-Host "Dashboard: $prefix" -ForegroundColor Cyan
Write-Host "Keep this window open. Press Ctrl+C to stop.`n" -ForegroundColor Gray
if (-not $NoBrowser) { Start-Process $prefix }

function Send-Bytes {
    param($Response, [byte[]]$Bytes, [int]$Code = 200, [string]$Type = 'application/json; charset=utf-8', [string]$Cache = 'no-store')
    $Response.StatusCode = $Code
    $Response.ContentType = $Type
    $Response.AddHeader('Cache-Control', $Cache)
    $Response.AddHeader('X-Content-Type-Options', 'nosniff')
    $Response.ContentLength64 = $Bytes.Length
    $Response.OutputStream.Write($Bytes, 0, $Bytes.Length)
    $Response.OutputStream.Close()
}

function Send-Json {
    param($Response, $Data, [int]$Code = 200)
    Send-Bytes $Response ([Text.Encoding]::UTF8.GetBytes(($Data | ConvertTo-Json -Depth 8 -Compress))) $Code
}

function Get-EffectiveStatus {
    $s = Read-WpJson $script:WpStatusFile
    if (-not $s) { return [pscustomobject](New-WpStatus) }
    if ($s.isRunning -and -not (Test-WpStatusAlive $s)) {
        Stop-WpJob "$($s.jobId)" 'error' (Get-WpStaleMessage $s)
        $s = Read-WpJson $script:WpStatusFile
    }
    return $s
}

function Start-Dispatch {
    param([string]$Action, [string]$Id)
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    Start-Process $ps -WindowStyle Hidden -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$($script:WpScripts)\launch.ps1`" -Stage dispatch -Action $Action -JobId $Id"
}

function Start-Scan {
    $id = [guid]::NewGuid().ToString('N').Substring(0, 12)
    Write-WpJson $script:WpScanFile ([ordered]@{ scanId = $id; state = 'scanning'; startedEpoch = (Get-WpEpoch); finishedEpoch = 0; error = '' })
    Start-Dispatch 'scan' $id
}

function Start-Job2 {
    param($Response, [object[]]$Packages, [bool]$AsAdmin, [string]$Message)
    if (-not $Packages -or -not $Packages.Count) { Send-Json $Response @{ success = $false; error = 'There is nothing to update here. Scan for updates first.' }; return }
    if ((Get-EffectiveStatus).isRunning) { Send-Json $Response @{ success = $false; error = 'An update is already running. Wait for it to finish or press Cancel.' } 409; return }
    $id = New-WpJob $Packages $AsAdmin
    try { Start-Dispatch 'update' $id }
    catch { Stop-WpJob $id 'error' $_.Exception.Message; Send-Json $Response @{ success = $false; error = $_.Exception.Message } 500; return }
    Send-Json $Response @{ success = $true; jobId = $id; message = $Message }
}

function Get-AdminBat {
    $list = @(Resolve-WpTarget 'ALL_ADMIN' | Where-Object { $_.id -match '^[A-Za-z0-9.+_\-]+\z' })
    $b = New-Object System.Collections.Generic.List[string]
    '@echo off', 'setlocal', 'title Winget Pulse - administrator update', 'set "WP_SELF=%~f0"', 'fltmc >nul 2>&1', 'if not errorlevel 1 goto run',
    'if /i "%~1"=="elevated" goto run', 'echo Requesting administrator permission. Click YES in the Windows prompt...',
    'powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath $env:ComSpec -ArgumentList (''/c \"\"'' + $env:WP_SELF + ''\" elevated\"'') -Verb RunAs"',
    'exit /b', ':run', 'echo ==========================================================', 'echo         WINGET PULSE - ADMINISTRATOR UPDATE',
    'echo ==========================================================' | ForEach-Object { $b.Add($_) }
    $n = 0
    foreach ($p in $list) {
        $n++
        $src = if (Test-WpSourceName "$($p.source)") { " --source $($p.source)" } else { '' }
        $b.Add('echo.'); $b.Add("echo [$n/$($list.Count)] $($p.id)")
        $b.Add("winget upgrade --id `"$($p.id)`" --exact$src --silent --include-unknown --accept-package-agreements --accept-source-agreements")
    }
    if (-not $n) { $b.Add('echo Nothing to update. Scan for updates in the dashboard first.') }
    $b.Add('echo.'); $b.Add('echo Finished.'); $b.Add('pause')
    return (($b -join "`r`n") + "`r`n")
}

function Invoke-Api {
    param($Request, $Response, [string]$Action, [hashtable]$Query)

    $hasHeader = ($Request.Headers['X-Winget-Pulse'] -eq '1')
    $isChange = $Action -in 'cancel', 'reset_status', 'update_user', 'update_admin', 'update_single'
    if ($isChange -and ($Request.HttpMethod -ne 'POST' -or -not $hasHeader)) {
        Send-Json $Response @{ success = $false; error = 'Reload the dashboard page (Ctrl+F5) and try again.' } 403; return
    }

    switch ($Action) {
        'ping' { Send-Json $Response @{ success = $true; app = 'winget-pulse' } }

        'check' {
            $force = $Query['refresh'] -eq '1'; $poll = $Query['poll'] -eq '1'
            $cache = Read-WpJson $script:WpCacheFile
            $scan = Read-WpJson $script:WpScanFile
            $now = Get-WpEpoch
            $st = 'idle'; if ($scan) { $st = "$($scan.state)" }
            $scanning = ($st -eq 'scanning' -and ($now - [int64]$scan.startedEpoch) -lt $script:WpScanLimit)
            $err = ''
            if ($st -eq 'error') { $err = "$($scan.error)" }
            if ($st -eq 'scanning' -and -not $scanning) { $err = 'The last scan did not finish. Scan again; details are in runtime\debug.log.' }
            $fresh = ($cache -and ($now - [int64]$cache.scanEpoch) -lt $cacheTtl)
            $failedJustNow = ($st -eq 'error' -and ($now - [int64]$scan.finishedEpoch) -lt 60)
            $wanted = $force -or (-not $poll -and -not $fresh -and -not $failedJustNow -and -not (Get-EffectiveStatus).isRunning)
            if ($wanted -and -not $scanning -and $hasHeader) { Start-Scan; $scanning = $true; $err = '' }

            $out = [ordered]@{ updates = @(); userUpdates = @(); adminUpdates = @(); system = @{}; summary = @{} }
            if ($cache) { foreach ($p in $cache.PSObject.Properties) { $out[$p.Name] = $p.Value } }
            foreach ($k in 'updates', 'userUpdates', 'adminUpdates') { $out[$k] = @($out[$k] | Where-Object { $_ }) }
            $out['success'] = $true; $out['hasData'] = [bool]$cache; $out['scanning'] = [bool]$scanning
            $out['scanError'] = $(if ($scanning) { '' } else { $err })
            Send-Json $Response $out
        }

        'status' {
            $s = Get-EffectiveStatus
            $out = New-WpStatus
            foreach ($p in $s.PSObject.Properties) { $out[$p.Name] = $p.Value }
            $out['results'] = @($out['results'] | Where-Object { $_ })
            $out['cancelRequested'] = ($s.isRunning -and (Test-WpCancelled "$($s.jobId)"))
            Send-Json $Response $out
        }

        { $_ -in 'cancel', 'reset_status' } {
            $s = Get-EffectiveStatus
            if (-not $s.isRunning) { Send-Json $Response @{ success = $true; cancelling = $false }; return }
            $before = Read-WpJson $script:WpCancelFile
            $again = ($before -and $before.jobId -eq $s.jobId -and ((Get-WpEpoch) - [int64]$before.epoch) -gt 10)
            if (-not $again) { Write-WpJson $script:WpCancelFile @{ jobId = "$($s.jobId)"; epoch = (Get-WpEpoch) } }
            if ($s.phase -eq 'running' -and -not $again) { Send-Json $Response @{ success = $true; cancelling = $true }; return }
            Stop-WpJob "$($s.jobId)" 'cancelled' 'Cancelled.'
            Send-Json $Response @{ success = $true; cancelling = $false }
        }

        'logs' {
            $lines = @()
            if ([IO.File]::Exists($script:WpLogFile)) {
                # Plain .NET strings: Get-Content strings would serialise as objects.
                $lines = @((Read-WpText $script:WpLogFile) -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -Last 200 | ForEach-Object { [string]::Copy($_) })
            }
            Send-Json $Response @{ success = $true; lines = [string[]]$lines }
        }

        'update_user' {
            $list = @(Resolve-WpTarget 'ALL_USER')
            Start-Job2 $Response $list $false "Update window opened for $($list.Count) app(s)."
        }

        'update_admin' {
            $list = @(Resolve-WpTarget 'ALL_ADMIN')
            Start-Job2 $Response $list $true "Click YES in the Windows permission prompt to update $($list.Count) app(s)."
        }

        'update_single' {
            $reader = New-Object System.IO.StreamReader($Request.InputStream, [Text.Encoding]::UTF8)
            $body = $null
            try { $body = $reader.ReadToEnd() | ConvertFrom-Json } catch {}
            $id = ''; if ($body) { $id = "$($body.id)" }
            if (-not (Test-WpPackageId $id)) { Send-Json $Response @{ success = $false; error = 'That package ID is not valid.' } 400; return }
            $cache = Read-WpJson $script:WpCacheFile
            $hit = $null; if ($cache) { $hit = @($cache.updates | Where-Object { $_ -and $_.id -eq $id }) | Select-Object -First 1 }
            if (-not $hit) { $hit = [pscustomobject]@{ id = $id; name = $id; source = ''; requiresAdmin = [bool]$body.requiresAdmin } }
            $msg = if ($hit.requiresAdmin) { "Click YES in the Windows permission prompt to update $($hit.name)." } else { "Update window opened for $($hit.name)." }
            Start-Job2 $Response @($hit) ([bool]$hit.requiresAdmin) $msg
        }

        'generate_admin_bat' {
            $Response.AddHeader('Content-Disposition', 'attachment; filename="Run_Winget_Admin_Update.bat"')
            Send-Bytes $Response ([Text.Encoding]::ASCII.GetBytes((Get-AdminBat))) 200 'application/octet-stream'
        }

        default { Send-Json $Response @{ success = $false; error = 'Unknown action.' } 404 }
    }
}

$types = @{ '.html' = 'text/html; charset=utf-8'; '.css' = 'text/css; charset=utf-8'; '.js' = 'application/javascript; charset=utf-8'; '.png' = 'image/png'; '.svg' = 'image/svg+xml'; '.ico' = 'image/x-icon' }
$assetsDir = [IO.Path]::GetFullPath("$rootDir\assets") + '\'

try {
    while ($listener.IsListening) {
        # GetContextAsync keeps Ctrl+C working; GetContext would block it.
        $task = $listener.GetContextAsync()
        while (-not $task.AsyncWaitHandle.WaitOne(250)) { }
        $context = $task.Result
        $request = $context.Request
        $response = $context.Response
        try {
            # The browser's own page is the only intended client.
            if (-not $request.IsLocal -or $request.Url.Host -notin 'localhost', '127.0.0.1', '::1', '[::1]') {
                Send-Json $response @{ success = $false; error = 'Winget Pulse only answers requests from this PC.' } 403
                continue
            }
            $path = $request.Url.LocalPath
            $query = @{}
            foreach ($k in $request.QueryString.AllKeys) { if ($k) { $query[$k] = $request.QueryString[$k] } }

            if ($path -eq '/api.php' -or $path -match '^/api(/|$)') {
                $action = $query['action']
                if (-not $action) { $action = ($path -replace '^/api(\.php)?/?', '') }
                if (-not $action) { $action = 'check' }
                Invoke-Api $request $response $action $query
            } elseif ($path -in '/', '/index.html', '/index.php') {
                Send-Bytes $response ([IO.File]::ReadAllBytes("$rootDir\index.html")) 200 $types['.html'] 'no-cache'
            } else {
                $file = [IO.Path]::GetFullPath($rootDir + $path.Replace('/', '\'))
                $type = $types[[IO.Path]::GetExtension($file).ToLower()]
                if ($type -and $file.StartsWith($assetsDir, [StringComparison]::OrdinalIgnoreCase) -and [IO.File]::Exists($file)) {
                    Send-Bytes $response ([IO.File]::ReadAllBytes($file)) 200 $type 'no-cache'
                } else {
                    Send-Bytes $response ([Text.Encoding]::UTF8.GetBytes('404 Not Found')) 404 'text/plain'
                }
            }
        } catch {
            Write-WpDebug "server error: $($_.Exception.Message) at line $($_.InvocationInfo.ScriptLineNumber)"
            try { Send-Json $response @{ success = $false; error = 'Internal error. See runtime\debug.log.' } 500 } catch { try { $response.Abort() } catch {} }
        }
    }
} finally {
    try { $listener.Stop(); $listener.Close() } catch {}
}
