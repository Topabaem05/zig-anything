// zig-anything value codec for PHP (JSON plus marker objects). Generated; do not edit.
final class __CODEC__
{
    const SAFE = 9007199254740992; // 2^53

    public static function enc($v)
    {
        if ($v === null || is_bool($v)) {
            return $v;
        }
        if (is_int($v)) {
            return ($v > self::SAFE || $v < -self::SAFE) ? ['$int' => (string)$v] : $v;
        }
        if (is_float($v)) {
            if (is_nan($v)) {
                return ['$nan' => 1];
            }
            if (is_infinite($v)) {
                return ['$inf' => $v > 0 ? 1 : -1];
            }
            if ($v == 0.0 && fdiv(1.0, $v) < 0) {
                return ['$negzero' => 1];
            }
            return $v;
        }
        if (is_string($v)) {
            return mb_check_encoding($v, 'UTF-8') ? $v : ['$bytes' => base64_encode($v)];
        }
        if (is_array($v)) {
            if (array_is_list($v)) {
                return array_map([self::class, 'enc'], $v);
            }
            $strKeys = true;
            foreach ($v as $k => $_) {
                if (!is_string($k)) {
                    $strKeys = false;
                    break;
                }
            }
            if ($strKeys && !(count($v) === 1 && str_starts_with((string)array_key_first($v), '$'))) {
                $o = [];
                foreach ($v as $k => $x) {
                    $o[$k] = self::enc($x);
                }
                return (object)$o;
            }
            $pairs = [];
            foreach ($v as $k => $x) {
                $pairs[] = [self::enc($k), self::enc($x)];
            }
            return ['$map' => $pairs];
        }
        return ['$repr' => is_object($v) ? get_class($v) : gettype($v)];
    }

    public static function dec($v)
    {
        if (!is_array($v)) {
            return $v;
        }
        if (array_is_list($v)) {
            return array_map([self::class, 'dec'], $v);
        }
        if (count($v) === 1) {
            $k = array_key_first($v);
            $x = $v[$k];
            switch ($k) {
                case '$nan':
                    return NAN;
                case '$inf':
                    return $x >= 0 ? INF : -INF;
                case '$negzero':
                    return -0.0;
                case '$int':
                    return (int)$x;
                case '$bytes':
                    return base64_decode($x);
                case '$tuple':
                case '$set':
                    return array_map([self::class, 'dec'], $x);
                case '$map':
                    $o = [];
                    foreach ($x as [$a, $b]) {
                        $o[self::dec($a)] = self::dec($b);
                    }
                    return $o;
                case '$undef':
                    return null;
            }
        }
        $o = [];
        foreach ($v as $k => $x) {
            $o[$k] = self::dec($x);
        }
        return $o;
    }

    public static function dumps($v): string
    {
        return json_encode(self::enc($v), JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE | JSON_PRESERVE_ZERO_FRACTION | JSON_THROW_ON_ERROR);
    }

    public static function loads(string $s)
    {
        // Objects become arrays; big integers stay exact as strings in $int.
        return json_decode($s, true, 512, JSON_THROW_ON_ERROR | JSON_BIGINT_AS_STRING);
    }

    /** The short class name of an exception, as the recording stores it. */
    public static function errType(\Throwable $e): string
    {
        $c = get_class($e);
        $i = strrpos($c, '\\');
        return $i === false ? $c : substr($c, $i + 1);
    }
}
