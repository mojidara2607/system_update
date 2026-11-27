# run_server_tests.ps1 - safe tests of both web servers, started the way run.bat does.
# Uses the fake winget and a temporary runtime folder; opens short-lived windows.
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests\run_server_tests.ps1
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$box = Join-Path $env:TEMP ('wp_srv_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory $box | Out-Null
$env:WINGET_PULSE_RUNTIME = Join-Path $box 'runtime'
$env:WINGET_PULSE_WINGET = Join-Path $PSScriptRoot 'fake_winget.cmd'
$env:WINGET_PULSE_WAIT = '1'
$env:FAKE_WINGET_DIR = $box
. "$root\scripts\common.ps1"
$script:pass = 0; $script:fail = 0
$hdr = @{ 'X-Winget-Pulse' = '1' }

function Check($name, $cond, $detail = '') {
    if ($cond) { $script:pass++; Write-Host "  ok    $name" -ForegroundColor Green }
    else { $script:fail++; Write-Host "  FAIL  $name  -> $detail" -ForegroundColor Red }
}
function Call($Method, $Path, $Headers = @{}, $Body = $null) {
    $a = @{ Uri = "$base$Path"; Method = $Method; Headers = $Headers; UseBasicParsing = $true; TimeoutSec = 20 }
    if ($null -ne $Body) { $a.Body = $Body; $a.ContentType = 'application/json' }
    try { $r = Invoke-WebRequest @a; $code = [int]$r.StatusCode; $text = $r.Content }
    catch {
        if (-not $_.Exception.Response) { return [pscustomobject]@{ code = 0; json = $null; text = $_.Exception.Message } }
        $code = [int]$_.Exception.Response.StatusCode
        $text = (New-Object IO.StreamReader($_.Exception.Response.GetResponseStream())).ReadToEnd()
    }
    if ($text -is [byte[]]) { $text = [Text.Encoding]::UTF8.GetString($text) }
    $j = $null; try { $j = $text | ConvertFrom-Json } catch {}
    [pscustomobject]@{ code = $code; json = $j; text = $text }
}
function Get-Api($action, $extra = '') { (Call Get "/api.php?action=$action$extra" $hdr).json }
function Wait-Status([scriptblock]$Until, [int]$Sec = 40) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    do { $s = Get-Api 'status'; if (& $Until $s) { return $s }; Start-Sleep -Milliseconds 400 } while ($sw.Elapsed.TotalSeconds -lt $Sec)
    return $s
}
function Stop-Tree($ProcId) { & "$env:SystemRoot\System32\taskkill.exe" /PID $ProcId /T /F 2>$null | Out-Null }

$modes = @(@{ Name = 'PHP built-in server'; Args = '' }, @{ Name = 'PowerShell server'; Args = '-NoPhp' })
$port = 4460
try {
    foreach ($m in $modes) {
        $port += 25
        $base = "http://localhost:$port"
        Write-Host "`n$($m.Name) (run.bat)" -ForegroundColor Cyan
        Get-ChildItem $box -Recurse -File | Remove-Item -Force -ErrorAction SilentlyContinue
        $srv = Start-Process "$env:SystemRoot\System32\cmd.exe" -ArgumentList "/c `"`"$root\run.bat`" -Port $port -NoBrowser $($m.Args)`"" -WindowStyle Hidden -PassThru
        $up = $false
        for ($i = 0; $i -lt 60; $i++) { Start-Sleep -Milliseconds 400; if ((Call Get '/api.php?action=ping').json.app -eq 'winget-pulse') { $up = $true; break } }
        Check 'server starts' $up
        if (-not $up) { Stop-Tree $srv.Id; continue }

        Check 'page' ((Call Get '/').text -match 'Winget Pulse')
        Check 'assets' ((Call Get '/assets/js/app.js?v=1').code -eq 200 -and (Call Get '/assets/css/style.css').code -eq 200)
        Check 'old /api/status address still works' ((Call Get '/api/status').json.phase -eq 'idle')
        foreach ($u in '/runtime/status.json', '/scripts/common.ps1', '/server.ps1', '/assets/../server.ps1', '/assets/%2e%2e/api.php.bak', '/.git/config') { Check "not served: $u" ((Call Get $u).code -in 403, 404) (Call Get $u).code }
        Check 'changes need POST and the app header' ((Call Post '/api.php?action=update_user').code -eq 403 -and (Call Get '/api.php?action=update_user' $hdr).code -eq 403)
        Check 'bad package id' ((Call Post '/api.php?action=update_single' $hdr '{"id":"a\" & calc & \""}').code -eq 400)
        Check 'unknown action' ((Call Get '/api.php?action=nope').code -eq 404)
        Check 'update before any scan gives a hint' ((Call Post '/api.php?action=update_user' $hdr '{}').json.error -match 'Scan')

        $sw = [Diagnostics.Stopwatch]::StartNew()
        $c = Get-Api 'check' '&refresh=1'
        Check 'scan request returns at once' ($c.scanning -and $sw.Elapsed.TotalSeconds -lt 4) "$($sw.Elapsed.TotalSeconds)s"
        $sw.Restart(); $null = Get-Api 'status'; Check 'server stays responsive while scanning' ($sw.Elapsed.TotalSeconds -lt 2) "$($sw.Elapsed.TotalSeconds)s"
        for ($i = 0; $i -lt 60; $i++) { Start-Sleep -Milliseconds 500; $c = Get-Api 'check' '&poll=1'; if (-not $c.scanning) { break } }
        Check 'scan result' (-not $c.scanning -and -not $c.scanError -and @($c.updates).Count -eq 6) "$($c.scanError) $(@($c.updates).Count)"
        Check 'fresh cache is reused' (-not (Get-Api 'check').scanning)

        $bat = (Call Get '/api.php?action=generate_admin_bat').text
        Check 'admin .bat lists each admin app, without Wampserver' ($bat -match '--id "Microsoft.VCRedist.2015\+.x64" --exact' -and $bat -notmatch 'Wampserver' -and $bat -notmatch 'vbs')

        $r = Call Post '/api.php?action=update_single' $hdr '{"id":"Fake.Ok"}'
        Check 'unknown id without admin flag starts' ($r.json.success) $r.text
        $busy = Call Post '/api.php?action=update_single' $hdr '{"id":"Fake.Ok"}'
        Check 'second start is refused while one runs' ($busy.code -eq 409) $busy.code
        $s = Wait-Status { param($s) -not $s.isRunning }
        Check 'update window ran and finished' ($s.phase -eq 'done' -and @($s.results)[0].status -eq 'success') "$($s.phase) $($s.message)"
        $l = Get-Api 'logs'
        Check 'log lines are plain text' (@($l.lines).Count -gt 2 -and @($l.lines)[0] -is [string] -and ($l.lines -join ' ') -match 'SUCCESS') "$(@($l.lines)[0])"

        $null = Call Post '/api.php?action=update_single' $hdr '{"id":"Fake.Slow"}'
        $s = Wait-Status { param($s) $s.step -match 'Downloading' }
        Check 'live step' ($s.step -match 'Downloading') "$($s.phase) $($s.step)"
        $r = Call Post '/api.php?action=cancel' $hdr '{}'
        $s = Wait-Status { param($s) -not $s.isRunning } 15
        Check 'cancel' ($r.json.cancelling -and $s.phase -eq 'cancelled') "$($s.phase) $($s.message)"

        $null = Call Post '/api.php?action=update_single' $hdr '{"id":"Fake.Slow"}'
        $s = Wait-Status { param($s) $s.phase -eq 'running' -and $s.step -match 'Downloading' }
        Stop-Tree $s.pid
        $j = Read-WpJson $script:WpStatusFile; $j.heartbeat = (Get-WpEpoch) - 50; Write-WpJson $script:WpStatusFile $j
        $s = Get-Api 'status'
        Check 'closed window does not stay "running"' (-not $s.isRunning -and $s.message -match 'closed') "$($s.phase) $($s.message)"

        $j = Read-WpJson $script:WpStatusFile; $j.isRunning = $true; $j.phase = 'awaiting-uac'; $j.deadline = (Get-WpEpoch) - 1; Write-WpJson $script:WpStatusFile $j
        $s = Get-Api 'status'
        Check 'unanswered permission prompt is released' (-not $s.isRunning -and $s.message -match 'permission prompt') "$($s.message)"
        Write-WpJson $script:WpStatusFile ([ordered]@{ isRunning = $true; startedAt = '2030-01-01 00:00:00'; currentPackage = 'x' })
        Check 'old-format stuck status is released' (-not (Get-Api 'status').isRunning)

        $again = Start-Process "$env:SystemRoot\System32\cmd.exe" -ArgumentList "/c `"`"$root\run.bat`" -Port $port -NoBrowser $($m.Args)`"" -WindowStyle Hidden -PassThru
        $null = $again.Handle
        Check 'second run.bat finds the running server and exits' ($again.WaitForExit(30000) -and $again.ExitCode -eq 0) "exit $($again.ExitCode)"
        Stop-Tree $srv.Id
        Start-Sleep 1
    }
} finally {
    Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -match 'fake_winget\.ps1' -or ($_.Name -eq 'php.exe' -and $_.CommandLine -match '-S localhost:4(48|51)') } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Milliseconds 500
    Remove-Item $box -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host "`n$($script:pass) passed, $($script:fail) failed" -ForegroundColor $(if ($script:fail) { 'Red' } else { 'Green' })
if ($script:fail) { exit 1 }
