<?php
// api.php - Backend API for Winget Pulse (Apache/WAMP and the PHP built-in server).
// It never runs winget itself. Under WAMP, PHP is the SYSTEM account in session 0:
// winget cannot start there and no window or UAC prompt is ever visible. It only
// writes a job file and starts scripts\launch.ps1, which moves the work onto the
// signed-in user's desktop.

const LAUNCH_LIMIT    = 45;   // seconds; same numbers as scripts\common.ps1
const HEARTBEAT_LIMIT = 45;
const SCAN_LIMIT      = 200;
const CACHE_TTL       = 180;

define('ROOT_DIR', __DIR__);
define('SCRIPTS_DIR', ROOT_DIR . DIRECTORY_SEPARATOR . 'scripts');
define('RUNTIME_DIR', getenv('WINGET_PULSE_RUNTIME') ?: ROOT_DIR . DIRECTORY_SEPARATOR . 'runtime');

header('Content-Type: application/json; charset=utf-8');
header('Cache-Control: no-store');
header('X-Content-Type-Options: nosniff');

if (!is_dir(RUNTIME_DIR)) {
    @mkdir(RUNTIME_DIR, 0777, true);
}

// ------------------------------------------------------------------ helpers

function respond(array $data, int $code = 200): void
{
    http_response_code($code);
    echo json_encode($data, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES | JSON_INVALID_UTF8_SUBSTITUTE);
    exit;
}

function path(string $name): string
{
    return RUNTIME_DIR . DIRECTORY_SEPARATOR . $name;
}

function read_json(string $name): ?array
{
    for ($i = 0; $i < 6; $i++) {
        clearstatcache(true, path($name));
        if (is_file(path($name))) {
            $raw = @file_get_contents(path($name));
            if (is_string($raw)) {
                $data = json_decode(trim(preg_replace('/^\xEF\xBB\xBF/', '', $raw)), true);
                if (is_array($data)) {
                    return $data;
                }
            }
        } elseif ($i >= 1) {
            return null;
        }
        usleep(40000);
    }
    return null;
}

function write_json(string $name, array $data): void
{
    $json = json_encode($data, JSON_PRETTY_PRINT | JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES | JSON_INVALID_UTF8_SUBSTITUTE);
    $tmp = path($name) . '.' . getmypid() . '.' . bin2hex(random_bytes(3)) . '.tmp';
    for ($i = 0; $i < 20; $i++) {
        if (@file_put_contents($tmp, $json) !== false && @rename($tmp, path($name))) {
            return;
        }
        usleep(50000);
    }
    @unlink($tmp);
    @file_put_contents(path($name), $json, LOCK_EX);
}

function debug(string $message): void
{
    @file_put_contents(path('debug.log'), '[epoch ' . time() . '] api.php (' . PHP_SAPI . ') ' . $message . "\r\n", FILE_APPEND);
}

function valid_id(string $id): bool
{
    return preg_match('/^[\p{L}\p{N}][\p{L}\p{N}.+_\-]{0,127}\z/u', $id) === 1;
}

// ----------------------------------------------------------------- security
// Only this PC, only under a local host name, and changes only from our own page:
// browsers cannot send the custom header from another site without permission.

function is_local_request(): bool
{
    $addr = $_SERVER['REMOTE_ADDR'] ?? '';
    if (!in_array($addr, ['127.0.0.1', '::1', '::ffff:127.0.0.1'], true)) {
        return false;
    }
    $host = strtolower(trim(preg_replace('/:\d+$/', '', $_SERVER['HTTP_HOST'] ?? ''), '[]'));
    return in_array($host, ['localhost', '127.0.0.1', '::1', strtolower((string) gethostname())], true)
        || preg_match('/\.(localhost|local|test)\z/', $host) === 1;
}

function has_app_header(): bool
{
    return ($_SERVER['HTTP_X_WINGET_PULSE'] ?? '') === '1';
}

function require_change_request(): void
{
    if (($_SERVER['REQUEST_METHOD'] ?? 'GET') !== 'POST' || !has_app_header()) {
        respond(['success' => false, 'error' => 'Reload the dashboard page (Ctrl+F5) and try again.'], 403);
    }
}

// ------------------------------------------------------------------- status

function empty_status(): array
{
    return [
        'jobId' => '', 'isRunning' => false, 'phase' => 'idle', 'pid' => null, 'asAdmin' => false,
        'currentPackage' => null, 'currentId' => null, 'step' => '', 'progressPercent' => 0,
        'completed' => 0, 'total' => 0, 'results' => [], 'startedAt' => null, 'startedEpoch' => 0,
        'endedAt' => null, 'heartbeat' => 0, 'deadline' => 0, 'message' => '',
    ];
}

// Same rule as Test-WpStatusAlive in common.ps1. Only epoch seconds are compared:
// PHP runs on UTC here while PowerShell writes local time.
function status_alive(array $s): bool
{
    if (empty($s['isRunning'])) {
        return false;
    }
    if (in_array($s['phase'] ?? '', ['launching', 'awaiting-uac'], true)) {
        return (int) ($s['deadline'] ?? 0) >= time();
    }
    return time() - (int) ($s['heartbeat'] ?? 0) <= HEARTBEAT_LIMIT;
}

function end_status(array $s, string $phase, string $message): array
{
    $s = array_merge(empty_status(), $s);
    $s['isRunning'] = false;
    $s['phase'] = $phase;
    $s['pid'] = null;
    $s['currentPackage'] = null;
    $s['currentId'] = null;
    $s['step'] = '';
    $s['message'] = $message;
    write_json('status.json', $s);
    return $s;
}

function effective_status(): array
{
    $s = read_json('status.json');
    if (!$s) {
        return empty_status();
    }
    if (!empty($s['isRunning']) && !status_alive($s)) {
        $why = [
            'launching' => 'The update window could not be opened. See runtime\\debug.log.',
            'awaiting-uac' => 'The Windows permission prompt was not answered, so nothing was updated.',
        ];
        $s = end_status($s, 'error', $why[$s['phase'] ?? ''] ?? 'The update window was closed before it finished.');
    }
    return array_merge(empty_status(), $s);
}

// ------------------------------------------------------------------ launching

function launch(string $action, string $jobId): void
{
    $ps = (getenv('SystemRoot') ?: 'C:\\Windows') . '\\System32\\WindowsPowerShell\\v1.0\\powershell.exe';
    $cmd = '"' . $ps . '" -NoProfile -ExecutionPolicy Bypass -File "' . SCRIPTS_DIR . '\\launch.ps1" -Stage dispatch -Action ' . $action . ' -JobId ' . $jobId;
    if (class_exists('COM')) {
        try {
            (new COM('WScript.Shell'))->Run($cmd, 0, false);
            debug("started $action $jobId via COM");
            return;
        } catch (\Throwable $e) {
            debug('COM failed: ' . $e->getMessage());
        }
    }
    $h = @popen('start "" /B ' . $cmd . ' >NUL 2>&1', 'r');
    if ($h === false) {
        throw new RuntimeException('Windows PowerShell could not be started.');
    }
    pclose($h);
    debug("started $action $jobId via popen");
}

function with_lock(callable $fn)
{
    $h = fopen(path('start.lock'), 'c');
    flock($h, LOCK_EX);
    try {
        return $fn();
    } finally {
        flock($h, LOCK_UN);
        fclose($h);
    }
}

function start_scan(): void
{
    $id = bin2hex(random_bytes(6));
    write_json('scan.json', ['scanId' => $id, 'state' => 'scanning', 'startedEpoch' => time(), 'finishedEpoch' => 0, 'error' => '']);
    try {
        launch('scan', $id);
    } catch (\Throwable $e) {
        write_json('scan.json', ['scanId' => $id, 'state' => 'error', 'startedEpoch' => time(), 'finishedEpoch' => time(), 'error' => $e->getMessage()]);
    }
}

function start_job(array $packages, bool $asAdmin, string $message): void
{
    if (!$packages) {
        respond(['success' => false, 'error' => 'There is nothing to update here. Scan for updates first.']);
    }
    $result = with_lock(function () use ($packages, $asAdmin, $message) {
        if (effective_status()['isRunning']) {
            return [['success' => false, 'error' => 'An update is already running. Wait for it to finish or press Cancel.'], 409];
        }
        $id = bin2hex(random_bytes(8));
        $list = array_map(fn($p) => ['id' => $p['id'], 'name' => $p['name'] ?? $p['id'], 'source' => $p['source'] ?? ''], array_values($packages));
        write_json('job.json', ['jobId' => $id, 'asAdmin' => $asAdmin, 'createdEpoch' => time(), 'packages' => $list]);
        @unlink(path('cancel.json'));
        @file_put_contents(path('stream.log'), '=== Update requested: ' . count($list) . ' package(s)' . ($asAdmin ? ', administrator' : '') . " ===\r\n");
        $s = empty_status();
        $s['jobId'] = $id;
        $s['isRunning'] = true;
        $s['phase'] = 'launching';
        $s['asAdmin'] = $asAdmin;
        $s['currentPackage'] = 'Opening the update window...';
        $s['total'] = count($list);
        $s['startedEpoch'] = time();
        $s['deadline'] = time() + LAUNCH_LIMIT;
        write_json('status.json', $s);
        try {
            launch('update', $id);
        } catch (\Throwable $e) {
            end_status($s, 'error', $e->getMessage());
            return [['success' => false, 'error' => $e->getMessage()], 500];
        }
        return [['success' => true, 'jobId' => $id, 'message' => $message], 200];
    });
    respond($result[0], $result[1]);
}

function cached_updates(): array
{
    $cache = read_json('cache_updates.json');
    $list = is_array($cache['updates'] ?? null) ? $cache['updates'] : [];
    return array_values(array_filter($list, fn($p) => is_array($p) && valid_id((string) ($p['id'] ?? ''))));
}

// -------------------------------------------------------------------- routes

if (!is_local_request()) {
    respond(['success' => false, 'error' => 'Winget Pulse only answers requests from this PC.'], 403);
}

$action = $_GET['action'] ?? 'check';

switch ($action) {
    case 'ping':
        respond(['success' => true, 'app' => 'winget-pulse']);

    case 'check':
        $force = ($_GET['refresh'] ?? '') === '1';
        $poll = ($_GET['poll'] ?? '') === '1';
        $cache = read_json('cache_updates.json');
        $scan = read_json('scan.json') ?? ['state' => 'idle'];
        $state = $scan['state'] ?? 'idle';
        $scanning = $state === 'scanning' && time() - (int) ($scan['startedEpoch'] ?? 0) < SCAN_LIMIT;
        $error = $state === 'error' ? (string) ($scan['error'] ?? '') : '';
        if ($state === 'scanning' && !$scanning) {
            $error = 'The last scan did not finish. Scan again; details are in runtime\\debug.log.';
        }

        $fresh = $cache && time() - (int) ($cache['scanEpoch'] ?? 0) < CACHE_TTL;
        $failedJustNow = $state === 'error' && time() - (int) ($scan['finishedEpoch'] ?? 0) < 60;
        $wanted = $force || (!$poll && !$fresh && !$failedJustNow && !effective_status()['isRunning']);
        if ($wanted && !$scanning && has_app_header()) {
            with_lock('start_scan');
            $scanning = true;
            $error = '';
        }

        $out = $cache ?: ['updates' => [], 'userUpdates' => [], 'adminUpdates' => [], 'system' => [], 'summary' => []];
        $out['success'] = true;
        $out['hasData'] = (bool) $cache;
        $out['scanning'] = $scanning;
        $out['scanError'] = $scanning ? '' : $error;
        respond($out);

    case 'status':
        $s = effective_status();
        $cancel = $s['isRunning'] ? read_json('cancel.json') : null;
        $s['cancelRequested'] = $cancel && ($cancel['jobId'] ?? '') === $s['jobId'];
        respond($s);

    case 'cancel':
    case 'reset_status':
        require_change_request();
        $s = effective_status();
        if (!$s['isRunning']) {
            respond(['success' => true, 'cancelling' => false, 'status' => $s]);
        }
        $before = read_json('cancel.json');
        $again = $before && ($before['jobId'] ?? '') === $s['jobId'] && time() - (int) ($before['epoch'] ?? 0) > 10;
        if (!$again) {
            write_json('cancel.json', ['jobId' => $s['jobId'], 'epoch' => time()]);
        }
        // A running worker stops itself within a second or two and reports back.
        if ($s['phase'] === 'running' && !$again) {
            respond(['success' => true, 'cancelling' => true, 'status' => $s]);
        }
        respond(['success' => true, 'cancelling' => false, 'status' => end_status($s, 'cancelled', 'Cancelled.')]);

    case 'logs':
        $file = path('stream.log');
        $lines = [];
        if (is_file($file)) {
            $h = @fopen($file, 'rb');
            if ($h) {
                $size = (int) (fstat($h)['size'] ?? 0);
                $from = max(0, $size - 65536);
                fseek($h, $from);
                $lines = preg_split('/\r?\n/', preg_replace('/^\xEF\xBB\xBF/', '', (string) stream_get_contents($h)));
                fclose($h);
                if ($from > 0) {
                    array_shift($lines);
                }
                $lines = array_values(array_filter($lines, fn($l) => trim($l) !== ''));
            }
        }
        respond(['success' => true, 'lines' => array_slice($lines, -200)]);

    case 'update_user':
        require_change_request();
        $list = array_filter(cached_updates(), fn($p) => empty($p['requiresAdmin']) && empty($p['manualOnly']));
        start_job($list, false, 'Update window opened for ' . count($list) . ' app(s).');

    case 'update_admin':
        require_change_request();
        $list = array_filter(cached_updates(), fn($p) => !empty($p['requiresAdmin']) && empty($p['manualOnly']));
        start_job($list, true, 'Click YES in the Windows permission prompt to update ' . count($list) . ' app(s).');

    case 'update_single':
        require_change_request();
        $input = json_decode((string) file_get_contents('php://input'), true) ?: [];
        $id = is_string($input['id'] ?? null) ? $input['id'] : '';
        if (!valid_id($id)) {
            respond(['success' => false, 'error' => 'That package ID is not valid.'], 400);
        }
        $pkg = ['id' => $id, 'name' => $id, 'source' => '', 'requiresAdmin' => !empty($input['requiresAdmin'])];
        foreach (cached_updates() as $p) {
            if ($p['id'] === $id) {
                $pkg = $p;
                break;
            }
        }
        $admin = !empty($pkg['requiresAdmin']);
        start_job([$pkg], $admin, $admin
            ? 'Click YES in the Windows permission prompt to update ' . $pkg['name'] . '.'
            : 'Update window opened for ' . $pkg['name'] . '.');

    case 'generate_admin_bat':
        $list = array_filter(cached_updates(), fn($p) => !empty($p['requiresAdmin']) && empty($p['manualOnly'])
            && preg_match('/^[A-Za-z0-9.+_\-]+\z/', $p['id']));
        $b = [
            '@echo off',
            'setlocal',
            'title Winget Pulse - administrator update',
            'set "WP_SELF=%~f0"',
            'fltmc >nul 2>&1',
            'if not errorlevel 1 goto run',
            'if /i "%~1"=="elevated" goto run',
            'echo Requesting administrator permission. Click YES in the Windows prompt...',
            'powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath $env:ComSpec -ArgumentList (\'/c \"\"\' + $env:WP_SELF + \'\" elevated\"\') -Verb RunAs"',
            'exit /b',
            ':run',
            'echo ==========================================================',
            'echo         WINGET PULSE - ADMINISTRATOR UPDATE',
            'echo ==========================================================',
        ];
        $n = 0;
        foreach ($list as $p) {
            $n++;
            $src = preg_match('/^[A-Za-z0-9][A-Za-z0-9._\-]*\z/', (string) ($p['source'] ?? '')) ? ' --source ' . $p['source'] : '';
            $b[] = 'echo.';
            $b[] = 'echo [' . $n . '/' . count($list) . '] ' . $p['id'];
            $b[] = 'winget upgrade --id "' . $p['id'] . '" --exact' . $src . ' --silent --include-unknown --accept-package-agreements --accept-source-agreements';
        }
        if (!$n) {
            $b[] = 'echo Nothing to update. Scan for updates in the dashboard first.';
        }
        $b[] = 'echo.';
        $b[] = 'echo Finished.';
        $b[] = 'pause';
        header('Content-Type: application/octet-stream');
        header('Content-Disposition: attachment; filename="Run_Winget_Admin_Update.bat"');
        echo implode("\r\n", $b) . "\r\n";
        exit;

    default:
        respond(['success' => false, 'error' => 'Unknown action.'], 404);
}
