<?php
// status.php - receptor de beacon do WinARM para hospedagem comum (cPanel/PHP).
// Sem banco: guarda o ultimo status em arquivo JSON ao lado, com token.
//   Gravar: GET/POST status.php?fase=winpe-drvload-ok&pct=97&token=SEU_TOKEN
//   Ler:    GET status.php?token=SEU_TOKEN   -> {"fase":...,"pct":...,"ts":...}
// O token vem de config.php (copie de config.example.php; NUNCA commite o
// config.php - ele esta no .gitignore) ou da variavel WINARM_BEACON_TOKEN.
declare(strict_types=1);

header('Content-Type: application/json; charset=utf-8');
header('Access-Control-Allow-Origin: *'); // dashboard no GitHub Pages; token continua obrigatorio
header('Cache-Control: no-store');

$config = [];
if (is_file(__DIR__ . '/config.php')) {
    $loaded = require __DIR__ . '/config.php';
    if (is_array($loaded)) {
        $config = $loaded;
    }
}
$expectedToken = (string)($config['token'] ?? (getenv('WINARM_BEACON_TOKEN') ?: ''));
$dataFile = __DIR__ . '/status-data.json';

function fail(int $code, string $msg): void
{
    http_response_code($code);
    echo json_encode(['erro' => $msg]);
    exit;
}

if ($expectedToken === '' || str_contains($expectedToken, 'TROQUE')) {
    fail(500, 'receptor nao configurado: copie config.example.php para config.php e defina o token');
}

$token = (string)($_REQUEST['token'] ?? '');
if (!hash_equals($expectedToken, $token)) {
    fail(403, 'token invalido');
}

$fase = (string)($_REQUEST['fase'] ?? '');
if ($fase !== '') {
    // escrita do beacon: fase curta e pct 0..100, nada alem disso e guardado
    if (!preg_match('/^[a-z0-9][a-z0-9\-]{0,60}$/', $fase)) {
        fail(400, 'fase invalida');
    }
    $pct = max(0, min(100, (int)($_REQUEST['pct'] ?? 0)));
    $status = [
        'fase' => $fase,
        'pct' => $pct,
        'ts' => gmdate('Y-m-d\TH:i:s\Z'),
    ];
    $fh = fopen($dataFile, 'c+');
    if ($fh === false) {
        fail(500, 'sem permissao de escrita na pasta do receptor');
    }
    flock($fh, LOCK_EX);
    ftruncate($fh, 0);
    rewind($fh);
    fwrite($fh, json_encode($status) . "\n");
    fflush($fh);
    flock($fh, LOCK_UN);
    fclose($fh);
    echo json_encode(['ok' => true] + $status);
    exit;
}

// leitura do ultimo status
if (is_file($dataFile)) {
    $raw = trim((string)file_get_contents($dataFile));
    $decoded = json_decode($raw, true);
    if (is_array($decoded) && isset($decoded['fase'])) {
        echo json_encode($decoded);
        exit;
    }
}
echo json_encode(['fase' => 'aguardando', 'pct' => 0, 'ts' => null]);
