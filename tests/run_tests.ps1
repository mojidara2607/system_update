# run_tests.ps1 - safe test suite: uses a fake winget and a temporary runtime folder.
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests\run_tests.ps1
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$box = Join-Path $env:TEMP ('wp_test_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory $box | Out-Null
$env:WINGET_PULSE_RUNTIME = Join-Path $box 'runtime'
$fake = Join-Path $PSScriptRoot 'fake_winget.cmd'
$env:WINGET_PULSE_WINGET = $fake
$env:WINGET_PULSE_WAIT = '1'
$env:FAKE_WINGET_DIR = $box
. "$root\scripts\common.ps1"
$ps = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
$script:pass = 0; $script:fail = 0

function Check($name, $cond, $detail = '') {
    if ($cond) { $script:pass++; Write-Host "  ok    $name" -ForegroundColor Green }
    else { $script:fail++; Write-Host "  FAIL  $name  -> $detail" -ForegroundColor Red }
}
function Section($n) { Write-Host "`n$n" -ForegroundColor Cyan }
function Reset-Box { Get-ChildItem $box -File | Remove-Item -Force; Get-ChildItem $env:WINGET_PULSE_RUNTIME -File -ErrorAction SilentlyContinue | Remove-Item -Force }
function New-Pk([string[]]$Ids) { @($Ids | ForEach-Object { [pscustomobject]@{ id = $_; name = $_; source = 'winget' } }) }
function Invoke-Job([string[]]$Ids, [bool]$Admin = $false) {
    $id = New-WpJob (New-Pk $Ids) $Admin
    $sw = [Diagnostics.Stopwatch]::StartNew()
    # Not piped: a pipe would be inherited by apps that installers start.
    $p = Start-Process $ps -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$root\scripts\update_worker.ps1`" -JobId $id -NoPause" -WindowStyle Hidden -PassThru
    $null = $p.Handle
    if (-not $p.WaitForExit(180000)) { Stop-Process -Id $p.Id -Force }
    $s = Read-WpJson $script:WpStatusFile
    $s | Add-Member secs $sw.Elapsed.TotalSeconds -PassThru
}
function One($id) {
    Reset-Box
    $s = Invoke-Job @($id)
    $r = @($s.results)[0]
    if (-not $r) { $r = [pscustomobject]@{ status = "no result: $($s.phase) $($s.message)"; ok = $false; message = '' } }
    $r | Add-Member secs $s.secs -PassThru | Add-Member final $s -PassThru
}
function Get-Calls($rx) { @(Get-Content "$box\calls.txt" -ErrorAction SilentlyContinue | Where-Object { $_ -match $rx }) }

try {
    Section 'Scanner: structured details'
    $d = @(ConvertFrom-WpDetails (Get-Content "$PSScriptRoot\fixture_details.txt" -Encoding UTF8))
    Check 'finds every upgradable package' ($d.Count -eq 6) "got $($d.Count)"
    Check 'version with a space is kept' ($d[0].currentVersion -eq 'ad 9.8.3') $d[0].currentVersion
    Check 'machine scope' ($d[0].scope -eq 'machine') $d[0].scope
    Check 'msix scope' ($d[1].scope -eq 'msix') $d[1].scope
    Check 'id with a plus sign' ($d[2].id -eq 'Microsoft.VCRedist.2015+.x64') $d[2].id
    Check 'bracket in Publisher is not a package' (-not ($d | Where-Object id -eq 'MSFT'))
    Check 'user scope' ($d[3].scope -eq 'user') $d[3].scope
    Check 'bracket in the name, translated labels' ($d[5].name -eq 'Editor [x64]' -and $d[5].scope -eq 'user' -and $d[5].currentVersion -eq '1.0') "$($d[5])"
    Check 'first source wins' ($d[5].source -eq 'msstore') $d[5].source
    $single = @(ConvertFrom-WpDetails @('PuTTY release 0.84 (64-bit) [PuTTY.PuTTY]', 'Version: 0.84.0.0', 'Local Identifier: ARP\Machine\X64\{A}', 'Available Upgrades:', '  winget [0.85.0.0]'))
    Check 'single result without (1/1)' ($single.Count -eq 1 -and $single[0].id -eq 'PuTTY.PuTTY')
    Check 'nothing found' (@(ConvertFrom-WpDetails @('No installed package found matching input criteria.')).Count -eq 0)

    Section 'Scanner: classic table fallback'
    $t = @(ConvertFrom-WpTable (Get-Content "$PSScriptRoot\fixture_table.txt" -Encoding UTF8))
    Check 'no row is dropped' ($t.Count -eq 6) "got $($t.Count)"
    Check 'widest row of a column' ([bool]($t | Where-Object id -eq 'EpicGames.EpicOnlineServices'))
    Check 'widest name' (($t | Where-Object id -eq 'Microsoft.VCRedist.2015+.x64').availableVersion -eq '14.52.37029.0')
    Check 'spaced version' (($t | Where-Object id -eq 'AnyDesk.AnyDesk').currentVersion -eq 'ad 9.8.3')
    Check 'explicit section' (($t | Where-Object id -eq 'Discord.Discord').requiresExplicit)
    $cjk = [string][char]0x5FAE + [char]0x4FE1
    $wide = @(ConvertFrom-WpTable @('Name       Id      Version Available Source', ('-' * 44), ($cjk + '       Foo.Bar 1.0     2.0       winget')))
    Check 'double-width names' ($wide.Count -eq 1 -and $wide[0].id -eq 'Foo.Bar' -and $wide[0].availableVersion -eq '2.0') "$wide"

    Section 'Package id validation'
    foreach ($g in 'Git.Git', 'Microsoft.VCRedist.2015+.x64', 'Notepad++.Notepad++', '9NBLGGH4NNS1', '7zip.7zip') { Check "accepts $g" (Test-WpPackageId $g) }
    foreach ($b in 'a" & calc & "', 'x;y', '..\x', '-Force', 'a b', 'a%b', '', "a`nb", "Git.Git`n", 'a|b', '$(x)') { Check "rejects [$($b -replace "`n", '\n')]" (-not (Test-WpPackageId $b)) }

    Section 'Full scan'
    Reset-Box
    & $ps -NoProfile -ExecutionPolicy Bypass -File "$root\scripts\check_updates.ps1" -Quiet | Out-Null
    $c = Read-WpJson $script:WpCacheFile
    Check 'cache written' ($c.success -and $c.summary.totalUpdates -eq 6) "$($c.summary)"
    Check 'user/admin split from real scope' ($c.summary.userUpdatesCount -eq 3 -and $c.summary.adminUpdatesCount -eq 3) "$($c.summary)"
    Check 'Wampserver is manual only' (($c.updates | Where-Object id -eq 'Wampserver.Wampserver').manualOnly)
    Check 'bulk target skips Wampserver' (-not (Resolve-WpTarget 'ALL_ADMIN' | Where-Object id -eq 'Wampserver.Wampserver') -and @(Resolve-WpTarget 'ALL_ADMIN').Count -eq 2)
    Check 'scan state done' ((Read-WpJson $script:WpScanFile).state -eq 'done')
    Write-WpJson $script:WpOverridesFile @{ 'AnyDesk.AnyDesk' = 'user' }
    & $ps -NoProfile -ExecutionPolicy Bypass -File "$root\scripts\check_updates.ps1" -Quiet | Out-Null
    Check 'learned override is applied' (-not ((Read-WpJson $script:WpCacheFile).updates | Where-Object id -eq 'AnyDesk.AnyDesk').requiresAdmin)
    Reset-Box
    $env:WINGET_PULSE_WINGET = Join-Path $box 'missing.exe'
    & $ps -NoProfile -ExecutionPolicy Bypass -File "$root\scripts\check_updates.ps1" -Quiet | Out-Null
    $env:WINGET_PULSE_WINGET = $fake
    $sc = Read-WpJson $script:WpScanFile
    Check 'missing winget gives a clear error' ($sc.state -eq 'error' -and $sc.error -match 'App Installer') "$sc"

    Section 'Worker: one package at a time'
    $r = One 'Fake.Ok';          Check 'success' ($r.status -eq 'success' -and $r.ok) $r.status
    Check 'final state is not running' (-not $r.final.isRunning -and $r.final.phase -eq 'done' -and $r.final.progressPercent -eq 100) "$($r.final.phase)"
    $calls = Get-Calls '^upgrade'
    Check 'uses exact id, source and no prompts' ($calls -match '--exact' -and $calls -match '--source winget' -and $calls -match '--disable-interactivity') "$calls"
    $r = One 'Fake.Plus+.x64';   Check 'id with plus sign' ($r.status -eq 'success') $r.status
    $r = One 'Fake.LaunchesApp'; Check 'installer that launches its app does not hang' ($r.status -eq 'success' -and $r.secs -lt 30) "$($r.status) $([int]$r.secs)s"
    $r = One 'Fake.Reboot';      Check 'restart needed counts as updated' ($r.status -eq 'reboot' -and $r.ok) $r.status
    $r = One 'Fake.Reboot3010';  Check 'MSI 3010 counts as updated' ($r.status -eq 'reboot') $r.status
    $r = One 'Fake.Busy';        Check 'waits for another installer, then succeeds' ($r.status -eq 'success' -and (Get-Content "$box\count_busy.txt") -eq '3') $r.status
    $r = One 'Fake.Hash';        Check 'bad checksum fails with a reason' ($r.status -eq 'failed' -and $r.message -match 'checksum') "$($r.status) $($r.message)"
    Check 'bad checksum refreshed the catalogue once' ((Get-Calls '^source update').Count -eq 1)
    Check 'bad checksum is never bypassed' ((Get-Calls 'ignore-security-hash').Count -eq 0)
    $r = One 'Fake.InUse';       Check 'open app is reported, not retried' ($r.status -eq 'inuse' -and (Get-Content "$box\count_inuse.txt") -eq '1') $r.status
    $r = One 'Fake.Broken';      Check 'installer error shows its code' ($r.status -eq 'failed' -and $r.message -match '1603' -and (Get-Content "$box\count_broken.txt") -eq '2') "$($r.status) $($r.message)"
    $r = One 'Fake.SecondTry';   Check 'second attempt can succeed' ($r.status -eq 'success') $r.status
    $r = One 'Fake.Mismatch';    Check 'unappliable update is not called up to date' ($r.status -eq 'failed' -and $r.message -match 'install technology') "$($r.status) $($r.message)"
    $r = One 'Fake.Current';     Check 'really up to date' ($r.status -eq 'uptodate' -and $r.ok) $r.status
    $r = One 'Fake.Unverified';  Check 'success is verified' ($r.status -eq 'unverified') $r.status
    $r = One 'Fake.NoElevate';   Check 'elevation refusal is learned' ($r.status -eq 'needs-user' -and (Read-WpJson $script:WpOverridesFile).'Fake.NoElevate' -eq 'user') $r.status
    $r = One 'Fake.Unknown';     Check 'unknown code is explained by winget' ($r.status -eq 'failed' -and $r.message -match 'Fake error text' -and $r.message -match '0x8a15ffff') "$($r.status) $($r.message)"
    $r = One 'Fake.Missing';     Check 'package not found' ($r.status -eq 'failed' -and $r.message -match 'could not find') "$($r.status) $($r.message)"

    Section 'Worker: whole job'
    Reset-Box
    $s = Invoke-Job @('Fake.Ok', 'Fake.Broken', 'Fake.Reboot')
    Check 'one failure does not stop the rest' (@($s.results).Count -eq 3 -and $s.results[2].ok -and -not $s.results[1].ok) "$($s.phase) $($s.message)"
    Check 'summary text' ($s.message -eq '2 updated, 1 need attention.') $s.message
    Reset-Box
    $s = Invoke-Job @('Fake.Current')
    Check 'an app that was already current is not called updated' ($s.message -eq '1 already up to date.') $s.message
    Reset-Box
    $s = Invoke-Job @('Fake.Ok') $true
    if (Test-WpAdmin) { Check 'admin job runs elevated' ($s.phase -eq 'done') }
    else { Check 'admin job without rights stops with a reason' ($s.phase -eq 'error' -and $s.message -match 'Administrator' -and -not $s.isRunning) "$($s.phase) $($s.message)" }
    Reset-Box
    $env:WINGET_PULSE_TIMEOUT = '4'
    $s = Invoke-Job @('Fake.Slow', 'Fake.Ok')
    $env:WINGET_PULSE_TIMEOUT = ''
    Check 'stuck package times out, next one runs' ($s.results[0].status -eq 'failed' -and $s.results[0].message -match 'without finishing' -and $s.results[1].status -eq 'success') "$($s.results | ConvertTo-Json -Compress)"
    Reset-Box
    $env:WINGET_PULSE_WINGET = Join-Path $box 'missing.exe'
    $s = Invoke-Job @('Fake.Ok')
    $env:WINGET_PULSE_WINGET = $fake
    Check 'missing winget ends the job with a reason' (-not $s.isRunning -and $s.phase -eq 'error' -and $s.message -match 'App Installer') "$($s.phase) $($s.message)"
    Reset-Box
    $s = Invoke-Job @('bad id & calc', 'Fake.Ok')
    Check 'invalid ids are dropped' (@($s.results).Count -eq 1 -and $s.results[0].id -eq 'Fake.Ok') "$($s.results | ConvertTo-Json -Compress)"

    Section 'Worker: cancel, close and takeover'
    function Start-Worker([string[]]$Ids) {
        $id = New-WpJob (New-Pk $Ids) $false
        $p = Start-Process $ps -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$root\scripts\update_worker.ps1`" -JobId $id -NoPause" -WindowStyle Hidden -PassThru
        $null = $p.Handle
        for ($i = 0; $i -lt 80; $i++) { Start-Sleep -Milliseconds 250; $s = Read-WpJson $script:WpStatusFile; if ($s.phase -eq 'running' -and $s.currentId -and $s.step -match 'Downloading') { break } }
        [pscustomobject]@{ Job = $id; Proc = $p; Status = $s }
    }
    Reset-Box
    $w = Start-Worker @('Fake.Slow', 'Fake.Ok')
    Check 'live step text' ($w.Status.step -match 'Downloading') $w.Status.step
    $h1 = [int64](Read-WpJson $script:WpStatusFile).heartbeat; Start-Sleep 6; $h2 = [int64](Read-WpJson $script:WpStatusFile).heartbeat
    Check 'heartbeat moves while a package runs' ($h2 -gt $h1) "$h1 $h2"
    Write-WpJson $script:WpCancelFile @{ jobId = $w.Job; epoch = (Get-WpEpoch) }
    $done = $w.Proc.WaitForExit(15000); $s = Read-WpJson $script:WpStatusFile
    Check 'cancel stops the worker' ($done -and -not $s.isRunning -and $s.phase -eq 'cancelled') "exited=$done $($s.phase)"
    Check 'cancel does not start the next package' ((Get-Calls '^upgrade.*Fake\.Ok').Count -eq 0)
    Reset-Box
    $w = Start-Worker @('Fake.Slow')
    Stop-Process -Id $w.Proc.Id -Force
    $s = Read-WpJson $script:WpStatusFile
    Check 'a killed window counts as alive only until the heartbeat limit' (Test-WpStatusAlive $s)
    $s.heartbeat = (Get-WpEpoch) - ($script:WpHeartbeatLimit + 1)
    Check 'then it is released' (-not (Test-WpStatusAlive $s))
    Check 'and the reason is clear' ((Get-WpStaleMessage $s) -match 'closed') (Get-WpStaleMessage $s)
    Reset-Box
    $w = Start-Worker @('Fake.Slow')
    $new = New-WpJob (New-Pk 'Fake.Ok') $false
    $done = $w.Proc.WaitForExit(20000)
    Check 'older worker yields to a newer job' ($done -and (Read-WpJson $script:WpStatusFile).jobId -eq $new) "exited=$done"

    Section 'Liveness rules'
    $now = Get-WpEpoch
    Check 'launching before its deadline' (Test-WpStatusAlive ([pscustomobject]@{ isRunning = $true; phase = 'launching'; deadline = $now + 5 }))
    Check 'launching after its deadline' (-not (Test-WpStatusAlive ([pscustomobject]@{ isRunning = $true; phase = 'launching'; deadline = $now - 1 })))
    Check 'uac after its deadline' (-not (Test-WpStatusAlive ([pscustomobject]@{ isRunning = $true; phase = 'awaiting-uac'; deadline = $now - 1 })))
    Check 'old-format status file is never "running"' (-not (Test-WpStatusAlive ([pscustomobject]@{ isRunning = $true; startedAt = '2030-01-01 00:00:00'; pid = 4 })))
    Check 'idle' (-not (Test-WpStatusAlive ([pscustomobject]@{ isRunning = $false })))
} finally {
    Get-CimInstance Win32_Process -Filter "Name='PING.EXE'" | Where-Object { $_.CommandLine -match '-n 60 127.0.0.1' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -match 'fake_winget\.ps1' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Milliseconds 500
    Remove-Item $box -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host "`n$($script:pass) passed, $($script:fail) failed" -ForegroundColor $(if ($script:fail) { 'Red' } else { 'Green' })
if ($script:fail) { exit 1 }
