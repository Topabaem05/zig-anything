// zig-anything PHP driver. The codec is prepended when the file is written.
//
//   driver.php analyze <file.php>          print analyze@1 JSON
//   driver.php original <unit.json>        JSONL requests on stdin -> outcomes
//   driver.php port <unit.json>            same, through the generated wrapper
//   driver.php bench <unit.json> <cases.jsonl> <ms>
//   driver.php benchside original|port <unit.json> <cases.jsonl> <ms>
// A PHP process cannot hold the original and the wrapper at once (they
// declare the same functions), so bench runs one process per side.

ini_set('display_errors', 'stderr');
error_reporting(E_ALL);

function za_type(string $t): string
{
    $t = trim($t);
    if ($t === '') {
        return 'any';
    }
    if ($t[0] === '?') {
        return za_type(substr($t, 1)) . '?';
    }
    $parts = array_map('trim', explode('|', $t));
    if (count($parts) > 1) {
        $null = in_array('null', $parts, true);
        $rest = array_values(array_filter($parts, fn($p) => $p !== 'null'));
        if (count($rest) === 1) {
            return za_type($rest[0]) . ($null ? '?' : '');
        }
        if (count($rest) === 2 && in_array('int', $rest, true) && in_array('float', $rest, true)) {
            return 'num' . ($null ? '?' : '');
        }
        return 'any';
    }
    if (preg_match('/^(?:list|array)<\s*(?:int\s*,\s*)?([^,]+)>$/', $t, $m)) {
        return 'list[' . za_type($m[1]) . ']';
    }
    if (preg_match('/^array<\s*string\s*,\s*(.+)>$/', $t, $m)) {
        return 'dict[str, ' . za_type($m[1]) . ']';
    }
    if (preg_match('/^(.+)\[\]$/', $t, $m)) {
        return 'list[' . za_type($m[1]) . ']';
    }
    $map = ['int' => 'int', 'float' => 'float', 'string' => 'str', 'bool' => 'bool', 'array' => 'list[any]', 'null' => 'None', 'void' => 'None', 'mixed' => 'any'];
    return $map[strtolower($t)] ?? 'any';
}

/** Top-level functions of a file, with parameter text kept for the wrapper. */
function za_analyze(string $path): void
{
    $src = file_get_contents($path);
    $toks = token_get_all($src);
    $n = count($toks);
    $functions = [];
    $risks = [];
    $ns = '';
    $depth = 0;
    $doc = '';
    $tx = fn($t) => is_array($t) ? $t[1] : $t;
    for ($i = 0; $i < $n; $i++) {
        $t = $toks[$i];
        if (is_array($t) && $t[0] === T_DOC_COMMENT) {
            $doc = $t[1];
            continue;
        }
        if ($t === '{' || (is_array($t) && ($t[0] === T_CURLY_OPEN || $t[0] === T_DOLLAR_OPEN_CURLY_BRACES))) {
            $depth++;
        } elseif ($t === '}') {
            $depth--;
        }
        if (is_array($t) && $t[0] === T_NAMESPACE && $depth === 0) {
            $j = $i + 1;
            $name = '';
            while ($j < $n && $toks[$j] !== ';' && $toks[$j] !== '{') {
                if (is_array($toks[$j]) && $toks[$j][0] !== T_WHITESPACE) {
                    $name .= $toks[$j][1];
                }
                $j++;
            }
            $ns = $name;
            continue;
        }
        if (is_array($t) && ($t[0] === T_IS_EQUAL || $t[0] === T_IS_NOT_EQUAL)) {
            $risks[] = ['line' => $t[2], 'kind' => 'loose-comparison', 'detail' => "'" . $t[1] . "' compares loosely (\"1\" == 1, null == false); the port must do the same"];
        }
        if (is_array($t) && $t[0] === T_STRING && in_array(strtolower($t[1]), ['rand', 'mt_rand', 'random_int', 'time', 'microtime', 'date', 'uniqid'], true)) {
            $risks[] = ['line' => $t[2], 'kind' => 'nondeterministic', 'detail' => 'uses ' . $t[1]];
        }
        if (is_array($t) && ($t[0] === T_ECHO || $t[0] === T_PRINT)) {
            $risks[] = ['line' => $t[2], 'kind' => 'io', 'detail' => 'uses ' . $t[1]];
        }
        if (!(is_array($t) && $t[0] === T_FUNCTION) || $depth !== 0) {
            // A docblock belongs to the function right after it only.
            if (!(is_array($t) && in_array($t[0], [T_WHITESPACE, T_COMMENT], true))) {
                $doc = '';
            }
            continue;
        }
        // function [&] name ( params ) [: type] {
        $j = $i + 1;
        while ($j < $n && is_array($toks[$j]) && $toks[$j][0] === T_WHITESPACE) {
            $j++;
        }
        $byref = false;
        if ($toks[$j] === '&' || (is_array($toks[$j]) && $toks[$j][1] === '&')) {
            $byref = true;
            $j++;
            while ($j < $n && is_array($toks[$j]) && $toks[$j][0] === T_WHITESPACE) {
                $j++;
            }
        }
        if (!is_array($toks[$j]) || $toks[$j][0] !== T_STRING) {
            continue; // closure
        }
        $name = $toks[$j][1];
        $line = $toks[$j][2];
        while ($j < $n && $toks[$j] !== '(') {
            $j++;
        }
        $j++;
        $pdepth = 0;
        $params = [];
        $cur = '';
        for (; $j < $n; $j++) {
            $x = $toks[$j];
            if ($x === '(' || $x === '[') {
                $pdepth++;
            } elseif (($x === ')' || $x === ']') && $pdepth > 0) {
                $pdepth--;
            } elseif ($x === ')' && $pdepth === 0) {
                break;
            } elseif ($x === ',' && $pdepth === 0) {
                $params[] = trim($cur);
                $cur = '';
                continue;
            }
            $cur .= $tx($x);
        }
        if (trim($cur) !== '') {
            $params[] = trim($cur);
        }
        $j++;
        $ret = '';
        while ($j < $n && $toks[$j] !== '{' && $toks[$j] !== ';') {
            $ret .= $tx($toks[$j]);
            $j++;
        }
        $ret = trim(ltrim(trim($ret), ':'));
        $docTypes = [];
        $docRet = '';
        if ($doc !== '') {
            if (preg_match_all('/@param\s+(\S+)\s+\$(\w+)/', $doc, $mm, PREG_SET_ORDER)) {
                foreach ($mm as $m) {
                    $docTypes[$m[2]] = $m[1];
                }
            }
            if (preg_match('/@return\s+(\S+)/', $doc, $m)) {
                $docRet = $m[1];
            }
        }
        $doc = '';
        if (str_starts_with($name, '_')) {
            continue;
        }
        if ($byref) {
            $risks[] = ['line' => $line, 'kind' => 'signature', 'detail' => "$name returns by reference; skipped"];
            continue;
        }
        $ps = [];
        $ok = true;
        foreach ($params as $p) {
            if (!preg_match('/^(.*?)(&)?\s*(\.\.\.)?\s*\$(\w+)(\s*=.*)?$/s', $p, $m)) {
                $ok = false;
                break;
            }
            if ($m[2] !== '' || ($m[3] ?? '') !== '') {
                $risks[] = ['line' => $line, 'kind' => 'signature', 'detail' => "$name: by-reference or variadic parameter '$p'; skipped"];
                $ok = false;
                break;
            }
            $hint = trim($m[1]);
            $pname = $m[4];
            $type = $docTypes[$pname] ?? $hint;
            $ps[] = ['name' => $pname, 'type' => za_type($type), 'ctype' => $p];
        }
        if (!$ok) {
            continue;
        }
        $functions[] = ['name' => $name, 'params' => $ps, 'returns' => za_type($docRet !== '' ? $docRet : $ret), 'creturns' => $ret, 'line' => $line];
    }
    echo json_encode(['schema' => 'zig-anything/analyze@1', 'lang' => 'php', 'source' => $path, 'module' => $ns, 'functions' => $functions, 'risks' => $risks], JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE), "\n";
}

function za_fq(array $unit, string $fn): string
{
    $ns = $unit['module'] ?? '';
    return $ns === '' ? $fn : $ns . '\\' . $fn;
}

function za_call_one(array $unit, string $fn, array $args): array
{
    $fq = za_fq($unit, $fn);
    if (!function_exists($fq)) {
        return ['err' => ['type' => 'ZartUnknownFunction', 'message' => $fn]];
    }
    ob_start();
    try {
        $r = $fq(...array_map([ZaCodec::class, 'dec'], $args));
        return ['ok' => ZaCodec::enc($r)];
    } catch (\Throwable $e) {
        return ['err' => ['type' => ZaCodec::errType($e), 'message' => $e->getMessage()]];
    } finally {
        ob_end_clean();
    }
}

function za_load(array $unit, string $mode): void
{
    if ($mode === 'port') {
        putenv('ZIG_ANYTHING_MODE=new');
        putenv('ZIG_ANYTHING_STRICT=1');
        require realpath($unit['wrapper']);
    } else {
        putenv('ZIG_ANYTHING_IMPORTING=1');
        ob_start();
        require realpath($unit['source']);
        ob_end_clean();
        putenv('ZIG_ANYTHING_IMPORTING');
    }
}

function za_serve(array $unit): void
{
    $in = fopen('php://stdin', 'r');
    $out = fopen('php://stdout', 'w');
    while (($line = fgets($in)) !== false) {
        $line = trim($line);
        if ($line === '') {
            continue;
        }
        $req = ZaCodec::loads($line);
        $res = za_call_one($unit, $req['fn'], $req['args']);
        fwrite($out, json_encode($res, JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE | JSON_PRESERVE_ZERO_FRACTION) . "\n");
        fflush($out);
    }
}

function za_cases(string $path): array
{
    $by = [];
    foreach (file($path, FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES) as $line) {
        $c = ZaCodec::loads($line);
        if (!empty($c['flaky'])) {
            continue;
        }
        $by[$c['fn']][] = array_map([ZaCodec::class, 'dec'], $c['args']);
    }
    ksort($by);
    return $by;
}

function za_benchside(array $unit, string $side, string $cases, int $ms): void
{
    za_load($unit, $side);
    $stats = null;
    if ($side === 'port' && class_exists('ZaStatsAccess', false) === false) {
        $lib = getenv('ZIG_ANYTHING_LIB');
        if ($lib) {
            try {
                $stats = \FFI::cdef('typedef struct { uint64_t calls, allocs, bytes, live, peak; } za_stats_t; void za_stats(za_stats_t*); void za_stats_reset(void);', realpath($lib));
            } catch (\Throwable $e) {
                $stats = null;
            }
        }
    }
    $rows = [];
    foreach (za_cases($cases) as $fn => $list) {
        $fq = za_fq($unit, $fn);
        $n = max(1, count($list));
        $pass = function () use ($fq, $list) {
            foreach ($list as $a) {
                ob_start();
                try {
                    $fq(...$a);
                } catch (\Throwable $e) {
                }
                ob_end_clean();
            }
        };
        $pass(); // warm up
        $rounds = 0;
        $start = hrtime(true);
        do {
            $pass();
            $rounds++;
            $el = hrtime(true) - $start;
        } while ($el < $ms * 1e6);
        $row = ['fn' => $fn, 'calls' => count($list), 'ns' => intdiv($el, $rounds * $n)];
        $m0 = memory_get_usage();
        memory_reset_peak_usage();
        $pass();
        $row['host_peak'] = max(0, memory_get_peak_usage() - $m0);
        if ($stats) {
            $s = $stats->new('za_stats_t');
            $stats->za_stats_reset();
            $stats->za_stats(\FFI::addr($s));
            $base = $s->live;
            $pass();
            $stats->za_stats(\FFI::addr($s));
            $row['native_allocs'] = round($s->allocs / $n, 3);
            $row['native_peak'] = max(0, $s->peak - $base);
        }
        $rows[] = $row;
    }
    echo json_encode($rows), "\n";
}

function za_bench(string $unitPath, string $cases, int $ms): void
{
    $sides = [];
    foreach (['original', 'port'] as $side) {
        $cmd = [PHP_BINARY, '-d', 'ffi.enable=1', $_SERVER['argv'][0], 'benchside', $side, $unitPath, $cases, (string)$ms];
        $p = proc_open($cmd, [1 => ['pipe', 'w'], 2 => STDERR], $pipes);
        $out = stream_get_contents($pipes[1]);
        fclose($pipes[1]);
        if (proc_close($p) !== 0) {
            fwrite(STDERR, "bench $side failed\n");
            exit(1);
        }
        foreach (json_decode(trim($out), true) as $r) {
            $sides[$side][$r['fn']] = $r;
        }
    }
    $rows = [];
    foreach ($sides['original'] as $fn => $o) {
        $p = $sides['port'][$fn] ?? null;
        if (!$p) {
            continue;
        }
        $row = ['fn' => $fn, 'calls' => $o['calls'], 'original_ns' => $o['ns'], 'port_ns' => $p['ns'], 'original_host_peak' => $o['host_peak'], 'port_host_peak' => $p['host_peak']];
        if (isset($p['native_allocs'])) {
            $row['port_native_allocs'] = $p['native_allocs'];
            $row['port_native_peak'] = $p['native_peak'];
        }
        $rows[] = $row;
    }
    echo json_encode(['schema' => 'zig-anything/bench@1', 'functions' => $rows]), "\n";
}

$argv = $_SERVER['argv'];
$mode = $argv[1] ?? '';
if ($mode === 'analyze') {
    za_analyze($argv[2]);
} elseif ($mode === 'original' || $mode === 'port') {
    $unit = json_decode(file_get_contents($argv[2]), true);
    za_load($unit, $mode);
    za_serve($unit);
} elseif ($mode === 'bench') {
    za_bench($argv[2], $argv[3], (int)$argv[4]);
} elseif ($mode === 'benchside') {
    za_benchside(json_decode(file_get_contents($argv[3]), true), $argv[2], $argv[4], (int)$argv[5]);
} else {
    fwrite(STDERR, "usage: driver.php analyze|original|port|bench ...\n");
    exit(2);
}
