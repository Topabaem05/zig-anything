// ---- zig-anything wrapper for unit "__UNIT__". Generated; do not edit.
//
// Require this file in place of __SOURCE_NAME__: it declares the same
// functions with the same signatures and calls the Zig port. With the
// unit's extension loaded (php -d extension=<lib dir>/za___UNIT__.so, built
// by `zig-anything build`), ints, floats, booleans, null, strings and lists
// of them go typed (za_call_v); everything else, and every call without the
// extension, goes as codec JSON through ext-ffi (za_call_id). Both give the
// same results and errors. ZIG_ANYTHING_TYPED=0 keeps every call on JSON. When the port cannot load, or
// ZIG_ANYTHING_MODE=old / ZIG_ANYTHING_UNIT___UNITENV__=original, it
// requires the original file instead. ZIG_ANYTHING_MODE=shadow runs both:
// the original is loaded from a copy under the namespace
// <namespace>\__za_original, mismatches go to ZIG_ANYTHING_SHADOW_LOG, and
// callers get the original's result. Environment:
//   ZIG_ANYTHING_STRICT=1                 never fall back to the original
//   ZIG_ANYTHING_LIB___UNITENV__=path     use another build of the library
//   ZIG_ANYTHING_FALLBACK_LOG=file        every fallback is logged here

final class __PORT__
{
    const FUNCTIONS = __FUNCTIONS__;
    const BATCHES = __BATCHES__;
    public static $ffi = null;
    /** Shadow mode: the namespace that holds the original's functions. */
    public static $shadowNs = null;
    private static $buf = null;
    private static $cap = 0;
    /** True when the unit's extension (za___UNIT__) takes typed calls. */
    private static $native = false;

    public static function libPath(): string
    {
        $p = getenv('ZIG_ANYTHING_LIB___UNITENV__');
        if ($p) {
            return $p;
        }
        $ext = PHP_OS_FAMILY === 'Darwin' ? 'dylib' : 'so';
        return __DIR__ . '/' . __LIB_DIR_REL__ . '/lib__LIB_BASE__.' . $ext;
    }

    /** Loads the library; null when the original should run instead. */
    public static function load(): ?\FFI
    {
        $mode = getenv('ZIG_ANYTHING_MODE') ?: 'new';
        if ($mode === 'old' || getenv('ZIG_ANYTHING_UNIT___UNITENV__') === 'original') {
            return null;
        }
        try {
            if (!extension_loaded('ffi')) {
                throw new \RuntimeException('zig-anything: ext-ffi is not loaded');
            }
            $ffi = \FFI::cdef('
                uint32_t za_abi_version(void);
                int32_t za_call_id(uint32_t id, const char *args, uint32_t args_len, char *out, uint32_t cap);
                uint32_t za_fetch_tagged(char *out, uint32_t cap);
                uint32_t za_fn_count(void);
                int32_t za_fn_name(uint32_t i, char *out, uint32_t cap);
                uintptr_t za_batch_new(uint32_t id, uint32_t param, const char *items, uint32_t len);
                int32_t za_batch_run(uintptr_t h, const char *args, uint32_t len, uint32_t threads, char *out, uint32_t cap);
                uint32_t za_batch_fetch(uintptr_t h, char *out, uint32_t cap);
                void za_batch_free(uintptr_t h);
            ', self::libPath());
            if ($ffi->za_abi_version() !== 1) {
                throw new \RuntimeException('zig-anything: unsupported ABI version');
            }
            $names = self::FUNCTIONS;
            if ($ffi->za_fn_count() !== count($names)) {
                throw new \RuntimeException('zig-anything: the library has other functions than this wrapper (refresh and rebuild)');
            }
            $nb = $ffi->new('char[512]');
            foreach ($names as $i => $name) {
                $n = $ffi->za_fn_name($i, $nb, 512);
                if ($n < 0 || \FFI::string($nb, $n) !== $name) {
                    throw new \RuntimeException('zig-anything: function order differs from the library (refresh and rebuild)');
                }
            }
        } catch (\Throwable $e) {
            if (getenv('ZIG_ANYTHING_STRICT') === '1') {
                throw $e;
            }
            $log = getenv('ZIG_ANYTHING_FALLBACK_LOG');
            if ($log) {
                file_put_contents($log, '__UNIT__ load: ' . $e->getMessage() . "\n", FILE_APPEND);
            }
            return null;
        }
        self::$cap = 1 << 16;
        self::$buf = $ffi->new('char[' . self::$cap . ']');
        self::$native = getenv('ZIG_ANYTHING_TYPED') !== '0' && function_exists('za_v_call___UNIT__') && za_v_init___UNIT__(self::libPath());
        if ($mode === 'shadow') {
            self::$shadowNs = self::loadOriginalAside();
        }
        return self::$ffi = $ffi;
    }

    /** Requires a copy of the original whose namespace ends in __za_original. */
    private static function loadOriginalAside(): string
    {
        $path = __DIR__ . '/' . __SOURCE_REL__;
        $src = file_get_contents($path);
        $dir = var_export(dirname(realpath($path)), true);
        $src = str_replace(['__DIR__', '__FILE__'], [$dir, var_export(realpath($path), true)], $src);
        if (preg_match('/^\s*namespace\s+([^;{\s]+)\s*;/m', $src, $m)) {
            $src = preg_replace('/^(\s*)namespace\s+([^;{\s]+)\s*;/m', '$1namespace $2\\__za_original;', $src, 1);
            $ns = $m[1] . '\\__za_original';
        } else {
            $src = preg_replace('/^<\?php(\s*declare\s*\([^)]*\)\s*;)?/', "<?php\$1\nnamespace __za_original___UNIT__;", $src, 1);
            $ns = '__za_original___UNIT__';
        }
        $tmp = sys_get_temp_dir() . '/za_original___UNIT___' . md5($src) . '.php';
        if (!is_file($tmp)) {
            file_put_contents($tmp, $src);
        }
        require_once $tmp;
        return $ns;
    }

    /** Runs the original and the port; logs a mismatch; acts as the original. */
    private static function shadow(int $id, array $args)
    {
        $f = '\\' . self::$shadowNs . '\\' . self::FUNCTIONS[$id];
        try {
            $wantValue = $f(...$args);
            $want = ['ok', __CODEC__::dumps($wantValue)];
        } catch (\Throwable $e) {
            $want = ['err', __CODEC__::errType($e)];
            $wantErr = $e;
        }
        try {
            $got = ['ok', __CODEC__::dumps(self::callPort($id, $args))];
        } catch (\Throwable $e) {
            $got = ['err', __CODEC__::errType($e)];
        }
        if ($want !== $got) {
            $log = getenv('ZIG_ANYTHING_SHADOW_LOG');
            if ($log) {
                file_put_contents($log, json_encode(['unit' => '__UNIT__', 'fn' => self::FUNCTIONS[$id], 'args' => array_map([__CODEC__::class, 'enc'], $args), 'original' => $want, 'port' => $got], JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE) . "\n", FILE_APPEND);
            }
        }
        if (isset($wantErr)) {
            throw $wantErr;
        }
        return $wantValue;
    }

    public static function error(string $type, string $message): \Throwable
    {
        foreach ([__NS_PREFIX__ . $type, '\\' . $type] as $c) {
            if (class_exists($c) && is_subclass_of($c, \Throwable::class)) {
                return new $c($message);
            }
        }
        return new __ERROR__($type, $message);
    }

    private static function result(string $s)
    {
        $v = __CODEC__::loads(substr($s, 1));
        if ($s[0] === 'o') {
            return __CODEC__::dec($v);
        }
        throw self::error($v['type'], $v['message']);
    }

    public static function call(int $id, array $args)
    {
        if (self::$shadowNs !== null) {
            return self::shadow($id, $args);
        }
        return self::callPort($id, $args);
    }

    private static function callPort(int $id, array $args)
    {
        if (self::$native) {
            $r = za_v_call___UNIT__($id, $args, $rc);
            if ($rc === 0) {
                return $r;
            }
            if ($rc === 1) {
                $x = __CODEC__::loads($r);
                throw self::error($x['type'], $x['message']);
            }
            if ($rc === 2) {
                return __CODEC__::dec(__CODEC__::loads($r));
            }
            if ($rc < 0) {
                throw new \OverflowException('zig-anything: za_call_v ran out of memory');
            }
            // 3: an argument the codec sends as a marker; the JSON path below.
        }
        $payload = '[' . implode(',', array_map([__CODEC__::class, 'dumps'], $args)) . ']';
        $ffi = self::$ffi;
        $n = $ffi->za_call_id($id, $payload, strlen($payload), self::$buf, self::$cap);
        if ($n < 0) {
            if ($n === -2147483648) {
                throw new \OverflowException('zig-anything: za_call_id ran out of memory');
            }
            self::$cap = max(self::$cap * 2, -$n);
            self::$buf = $ffi->new('char[' . self::$cap . ']');
            $n = $ffi->za_fetch_tagged(self::$buf, self::$cap);
        }
        return self::result(\FFI::string(self::$buf, $n));
    }

    /** Batch: the items cross once; returns the batch handle. */
    public static function batchNew(int $id, int $param, array $items): int
    {
        $payload = '[' . implode(',', array_map([__CODEC__::class, 'dumps'], $items)) . ']';
        $h = self::$ffi->za_batch_new($id, $param, $payload, strlen($payload));
        if ($h === 0) {
            throw new \OverflowException('zig-anything: za_batch_new failed');
        }
        return $h;
    }

    public static function batchRun(int $h, array $args, int $threads): array
    {
        $payload = '[' . implode(',', array_map([__CODEC__::class, 'dumps'], $args)) . ']';
        $ffi = self::$ffi;
        $n = $ffi->za_batch_run($h, $payload, strlen($payload), $threads, self::$buf, self::$cap);
        if ($n < 0) {
            if ($n === -2147483648) {
                throw new \OverflowException('zig-anything: za_batch_run ran out of memory');
            }
            $cap = -$n;
            $buf = $ffi->new('char[' . $cap . ']');
            $n = $ffi->za_batch_fetch($h, $buf, $cap);
            return self::result(\FFI::string($buf, $n));
        }
        return self::result(\FFI::string(self::$buf, $n));
    }
}

if (!class_exists(__ERROR__::class, false)) {
    /** An error type the port raised that PHP has no class for. */
    final class __ERROR_SHORT__ extends \RuntimeException
    {
        public $type;

        public function __construct(string $type, string $message)
        {
            parent::__construct($message);
            $this->type = $type;
        }
    }
}

/** Keeps `items` in the Zig port. `run(...$args)` calls the function over
 *  every item, with the item at the batched position and `$args` around it,
 *  on up to `threads` threads (0: one per CPU), and returns the results; the
 *  first failing item throws its error, as a loop would. Without the port it
 *  loops over the original. */
abstract class __BATCH__
{
    const FN = '';
    const ID = 0;
    const PARAM = 0;
    public array $items;
    private int $threads;
    private int $h = 0;

    public function __construct(iterable $items, int $threads = 0)
    {
        $this->items = is_array($items) ? array_values($items) : iterator_to_array($items, false);
        $this->threads = $threads;
        if (__PORT__::$ffi !== null) {
            $this->h = __PORT__::batchNew(static::ID, static::PARAM, $this->items);
        }
    }

    public function run(...$args): array
    {
        if ($this->h === 0) {
            $f = __NS_PREFIX__ . static::FN;
            $before = array_slice($args, 0, static::PARAM);
            $after = array_slice($args, static::PARAM);
            return array_map(fn($x) => $f(...$before, ...[$x], ...$after), $this->items);
        }
        return __PORT__::batchRun($this->h, $args, $this->threads);
    }

    public function close(): void
    {
        if ($this->h !== 0) {
            __PORT__::$ffi->za_batch_free($this->h);
            $this->h = 0;
        }
    }

    public function __destruct()
    {
        $this->close();
    }
}

__BATCH_CLASSES__
if (__PORT__::load() === null) {
    require_once __DIR__ . '/' . __SOURCE_REL__;
} else {
__FUNCS__
}
