# start.ps1 - Starts the dashboard for run.bat: PHP if it works, otherwise the
# built-in PowerShell server.
param(
    [int]$Port = 4321,
    [switch]$NoBrowser,
    [switch]$NoPhp
)

. "$PSScriptRoot\common.ps1"
$ErrorActionPreference = 'Stop'

function Test-PortFree {
    param([int]$P)
    foreach ($ip in [Net.IPAddress]::Loopback, [Net.IPAddress]::IPv6Loopback) {
        $l = New-Object Net.Sockets.TcpListener($ip, $P)
        $l.ExclusiveAddressUse = $true
        try { $l.Start() } catch { return $false } finally { try { $l.Stop() } catch {} }
    }
    return $true
}

function Test-Pulse {
    param([int]$P)
    try {
        $r = Invoke-WebRequest "http://localhost:$P/api.php?action=ping" -UseBasicParsing -TimeoutSec 3
        return ($r.Content -match '"winget-pulse"')
    } catch { return $false }
}

if (-not (Resolve-WpWinget)) {
    Write-Host '[WARNING] winget is not available. Install or update "App Installer" from the Microsoft Store:' -ForegroundColor Yellow
    Write-Host '          https://aka.ms/getwinget' -ForegroundColor Yellow
    Write-Host ''
} else { Write-Host "[OK] winget $($script:WpWingetVersion)" -ForegroundColor Green }

$chosen = 0
for ($p = $Port; $p -lt $Port + 20; $p++) {
    if (Test-PortFree $p) { $chosen = $p; break }
    if (Test-Pulse $p) {
        Write-Host "[OK] Winget Pulse is already running on port $p." -ForegroundColor Green
        if (-not $NoBrowser) { Start-Process "http://localhost:$p/" }
        exit 0
    }
    Write-Host "[INFO] Port $p is used by another program, trying the next one." -ForegroundColor DarkGray
}
if (-not $chosen) { Write-Host "[ERROR] No free port between $Port and $($Port + 19)." -ForegroundColor Red; exit 1 }

$php = $null
if (-not $NoPhp) {
    $c = Get-Command php.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($c) {
        $t = Invoke-WpProcess -File $c.Source -Arguments '-r "echo PHP_VERSION_ID;"' -TimeoutSec 15
        $v = 0
        if ($t.ExitCode -eq 0 -and $t.Output.Count -and [int]::TryParse($t.Output[-1], [ref]$v) -and $v -ge 70400) { $php = $c.Source }
    }
}

if ($php) {
    Write-Host "[OK] Starting with PHP on http://localhost:$chosen/" -ForegroundColor Green
    # Relative paths on purpose: a quoted folder that ends in a backslash breaks the command line.
    $proc = Start-Process $php -ArgumentList "-S localhost:$chosen router.php" -WorkingDirectory $script:WpRoot -NoNewWindow -PassThru
    $null = $proc.Handle
    try {
        $up = $false
        for ($i = 0; $i -lt 30 -and -not $proc.HasExited; $i++) { if (Test-Pulse $chosen) { $up = $true; break }; Start-Sleep -Milliseconds 300 }
        if ($up) {
            if (-not $NoBrowser) { Start-Process "http://localhost:$chosen/" }
            Write-Host 'Keep this window open. Press Ctrl+C to stop.' -ForegroundColor Cyan
            while (-not $proc.HasExited) { Start-Sleep -Milliseconds 500 }
            exit 0
        }
        Write-Host '[INFO] The PHP server did not start; using the built-in server instead.' -ForegroundColor Yellow
    } finally { if (-not $proc.HasExited) { try { $proc.Kill() } catch {} } }
}

& "$($script:WpRoot)\server.ps1" -Port $chosen -NoBrowser:$NoBrowser
exit $LASTEXITCODE
