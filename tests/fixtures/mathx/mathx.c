/* mathx: small C functions used as an "original" in zig-anything tests. */
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

/* Floor division (like Python //). b == 0 gives 0. */
int floor_div(int a, int b) {
    if (b == 0) return 0;
    if (a == INT32_MIN && b == -1) return INT32_MIN; /* avoid overflow */
    int q = a / b;
    if ((a % b != 0) && ((a < 0) != (b < 0))) q -= 1;
    return q;
}

/* FNV-1a hash of a NUL-terminated string. */
uint32_t fnv1a(const char *s) {
    uint32_t h = 2166136261u;
    for (; *s; s++) {
        h ^= (unsigned char)*s;
        h *= 16777619u;
    }
    return h;
}

size_t count_vowels(const char *s) {
    size_t n = 0;
    for (; *s; s++)
        if (strchr("aeiouAEIOU", *s)) n++;
    return n;
}

double lerp(double a, double b, double t) { return a + (b - a) * t; }

float halve(float x) { return x / 2.0f; }

bool is_pow2(uint64_t x) { return x != 0 && (x & (x - 1)) == 0; }

/* Crashes on purpose for negative input: zig-anything records crash:SEGV. */
int checked_half(int x) {
    if (x < 0) {
        volatile int *p = 0;
        return *p;
    }
    return x / 2;
}

static int helper(int x) { return x + 1; }

int uses_helper(int x) { return helper(x) - 1; }
