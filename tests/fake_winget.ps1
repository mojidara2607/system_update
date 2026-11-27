# fake_winget.ps1 - stands in for winget.exe in the tests. Installs nothing.
[Console]::OutputEncoding = New-Object Text.UTF8Encoding($false)
$dir = $env:FAKE_WINGET_DIR
$line = $args -join ' '
Add-Content -LiteralPath (Join-Path $dir 'calls.txt') -Value $line -Encoding ascii
if ($line -match '--version') { 'v9.9.9'; exit 0 }
if ($line -match '^error') { '0x8a15ffff : FAKE_ERROR'; 'Fake error text from winget'; exit 0 }
if ($line -match '^source update') { exit 0 }

function Get-Count($key) {
    $f = Join-Path $dir "count_$key.txt"
    $n = 0; if (Test-Path $f) { $n = [int](Get-Content $f) }
    $n++; Set-Content $f $n; return $n
}
$id = ''
if ($line -match '--id\s+(\S+)') { $id = $Matches[1].Trim('"') }

if ($line -match '^list' -and -not $id) { Get-Content (Join-Path $PSScriptRoot 'fixture_details.txt') -Encoding UTF8; exit 0 }
if ($line -match '^list') {
    if ($id -in 'Fake.Mismatch', 'Fake.Unverified') { "Fake [$id]"; 'Version: 1'; 'Local Identifier: ARP\Machine\X64\x'; 'Available Upgrades:'; '  winget [2]'; exit 0 }
    'No installed package found matching input criteria.'; exit 0
}

"Found Fake [$id] Version 2.0"
'Downloading https://example.invalid/setup.exe'
switch ($id) {
    'Fake.Ok'         { 'Successfully installed'; exit 0 }
    'Fake.Plus+.x64'  { 'Successfully installed'; exit 0 }
    'Fake.Unverified' { 'Successfully installed'; exit 0 }
    'Fake.LaunchesApp' { cmd /c 'start "" /b ping -n 60 127.0.0.1'; exit 0 }
    'Fake.Reboot'     { exit 0x8a150109 }
    'Fake.Reboot3010' { 'Installer failed with exit code: 3010'; exit 0x8a150006 }
    'Fake.Busy'       { if ((Get-Count 'busy') -lt 3) { 'Installer failed with exit code: 1618'; exit 0x8a150006 }; exit 0 }
    'Fake.Hash'       { 'Installer hash does not match'; exit 0x8a150011 }
    'Fake.InUse'      { $null = Get-Count 'inuse'; exit 0x8a150101 }
    'Fake.Broken'     { $null = Get-Count 'broken'; 'Installer failed with exit code: 1603'; exit 0x8a150006 }
    'Fake.SecondTry'  { if ((Get-Count 'second') -lt 2) { 'Installer failed with exit code: 1'; exit 0x8a150006 }; exit 0 }
    'Fake.Mismatch'   { 'A newer version was found, but the install technology is different from the current version installed.'; exit 0x8a15002b }
    'Fake.Current'    { 'No available upgrade found.'; exit 0x8a15002b }
    'Fake.NoElevate'  { exit 0x8a150056 }
    'Fake.Unknown'    { exit 0x8a15ffff }
    'Fake.Slow'       { Start-Sleep -Seconds 60; exit 0 }
}
exit 0x8a150014
