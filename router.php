<?php
// router.php - Router for the PHP built-in server (started by run.bat).
$uri = urldecode((string) parse_url($_SERVER['REQUEST_URI'], PHP_URL_PATH));

if ($uri === '/api.php' || strpos($uri, '/api/') === 0) {
    $name = trim(substr($uri, 4), '/');
    if ($uri !== '/api.php' && $name !== '' && !isset($_GET['action'])) {
        $_GET['action'] = $name;
    }
    require __DIR__ . '/api.php';
    exit;
}

// Only the page itself and its assets are public; scripts and runtime files are not.
$types = ['css' => 'text/css', 'js' => 'application/javascript', 'png' => 'image/png', 'svg' => 'image/svg+xml', 'ico' => 'image/x-icon'];
$file = realpath(__DIR__ . $uri);
$assets = realpath(__DIR__ . '/assets') . DIRECTORY_SEPARATOR;
if ($file && strpos($file, $assets) === 0 && is_file($file)) {
    $ext = strtolower(pathinfo($file, PATHINFO_EXTENSION));
    header('Content-Type: ' . ($types[$ext] ?? 'application/octet-stream') . (in_array($ext, ['css', 'js'], true) ? '; charset=utf-8' : ''));
    header('Cache-Control: no-cache');
    readfile($file);
    exit;
}

if ($uri === '/' || $uri === '/index.html' || $uri === '/index.php') {
    header('Content-Type: text/html; charset=utf-8');
    header('Cache-Control: no-cache');
    readfile(__DIR__ . '/index.html');
    exit;
}

http_response_code(404);
header('Content-Type: text/plain');
echo '404 Not Found';
