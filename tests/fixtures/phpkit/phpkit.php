<?php

namespace App\Text;

/** Lower-case ASCII words joined by '-'. */
function slug(string $s): string
{
    $words = preg_split('/[^A-Za-z0-9]+/', $s, -1, PREG_SPLIT_NO_EMPTY);
    return strtolower(implode('-', $words));
}

function clamp(int $x, int $lo, int $hi): int
{
    if ($lo > $hi) {
        throw new \InvalidArgumentException("lo > hi");
    }
    return max($lo, min($x, $hi));
}

function int_div(int $a, int $b): int
{
    return intdiv($a, $b);
}

/**
 * @param float[] $xs
 */
function mean(array $xs): float
{
    if (count($xs) === 0) {
        throw new \ValueError("mean of an empty list");
    }
    return array_sum($xs) / count($xs);
}

/**
 * Words of $s split on ASCII spaces, at most $limit of them.
 * @return string[]
 */
function words(string $s, int $limit = 3): array
{
    if ($limit < 0) {
        throw new \ValueError("negative limit");
    }
    $parts = preg_split('/[ \t\n\r\0\x0B]+/', trim($s), -1, PREG_SPLIT_NO_EMPTY);
    return array_slice($parts, 0, $limit);
}

function _helper(): void
{
}
