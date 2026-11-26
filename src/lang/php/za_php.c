/* zig-anything native calls for PHP unit "__UNIT__". Generated; do not edit.
 *
 * za_v_call___UNIT__(int $id, array $args, &$rc) converts PHP values to
 * za_call_v records in C (no JSON, no FFI per call) and the typed result
 * back, as the codec would give it. $rc: 0 the result; 1 an error (returns
 * the {"type","message"} JSON); 2 a result as JSON text (returned); 3 an
 * argument the codec sends as a marker, such as a map (the wrapper then
 * calls through JSON); -1 out of memory. za_v_init___UNIT__($lib) opens the
 * port library. Load it with -d extension=<path> or a php.ini line (PHP
 * cannot load it from a script by path); without it the wrapper keeps the
 * JSON path. Built for the PHP whose php-config it was compiled with. */
#include "php.h"
#include <dlfcn.h>
#include <math.h>
#include <stdint.h>
#include <string.h>

typedef struct { uint32_t tag; uint32_t pad; uint64_t a; uint64_t n; } ZaArg;
typedef int32_t (*ZaCallV)(uint32_t id, const ZaArg *args, uint32_t n, ZaArg *out);

static ZaCallV za_call_v;
static ZaArg *za_recs;
static size_t za_cap;
static size_t za_used;

static int za_count(zval *v, int depth, size_t *n) {
    ZVAL_DEREF(v);
    if (Z_TYPE_P(v) != IS_ARRAY) return 0;
    if (depth > 32 || !zend_array_is_list(Z_ARRVAL_P(v))) return -1;
    *n += zend_hash_num_elements(Z_ARRVAL_P(v));
    zval *x;
    ZEND_HASH_FOREACH_VAL(Z_ARRVAL_P(v), x) {
        if (za_count(x, depth + 1, n) != 0) return -1;
    } ZEND_HASH_FOREACH_END();
    return 0;
}

static int za_put(zval *v, ZaArg *r) {
    ZVAL_DEREF(v);
    memset(r, 0, sizeof *r);
    switch (Z_TYPE_P(v)) {
    case IS_NULL: r->tag = 0; return 0;
    case IS_FALSE: r->tag = 1; return 0;
    case IS_TRUE: r->tag = 1; r->a = 1; return 0;
    case IS_LONG: r->tag = 2; r->a = (uint64_t)(int64_t)Z_LVAL_P(v); return 0;
    case IS_DOUBLE: {
        double d = Z_DVAL_P(v);
        r->tag = 4;
        memcpy(&r->a, &d, sizeof d);
        return 0;
    }
    /* Invalid UTF-8 is a $bytes marker in JSON: zart answers code 3 for it. */
    case IS_STRING:
        r->tag = 5;
        r->a = (uint64_t)(uintptr_t)Z_STRVAL_P(v);
        r->n = (uint64_t)Z_STRLEN_P(v);
        return 0;
    case IS_ARRAY: {
        uint32_t len = zend_hash_num_elements(Z_ARRVAL_P(v));
        ZaArg *items = za_recs + za_used;
        za_used += len;
        uint32_t i = 0;
        zval *x;
        ZEND_HASH_FOREACH_VAL(Z_ARRVAL_P(v), x) {
            if (za_put(x, &items[i++]) != 0) return -1;
        } ZEND_HASH_FOREACH_END();
        r->tag = 7;
        r->a = (uint64_t)(uintptr_t)items;
        r->n = len;
        return 0;
    }
    }
    return -1;
}

static void za_value(const ZaArg *r, zval *out, int depth) {
    switch (r->tag) {
    case 0: ZVAL_NULL(out); return;
    case 1: ZVAL_BOOL(out, r->a != 0); return;
    case 2: ZVAL_LONG(out, (zend_long)(int64_t)r->a); return;
    /* The JSON has {"$int": "..."}, and (int) of it saturates. */
    case 3: ZVAL_LONG(out, r->a > (uint64_t)ZEND_LONG_MAX ? ZEND_LONG_MAX : (zend_long)r->a); return;
    case 4: {
        double d;
        memcpy(&d, &r->a, sizeof d);
        ZVAL_DOUBLE(out, isnan(d) ? ZEND_NAN : d);
        return;
    }
    case 5: ZVAL_STRINGL(out, (const char *)(uintptr_t)r->a, (size_t)r->n); return;
    case 7:
    case 10: {
        array_init_size(out, (uint32_t)r->n);
        const ZaArg *items = (const ZaArg *)(uintptr_t)r->a;
        for (uint64_t i = 0; i < r->n && depth < 64; i++) {
            zval x;
            za_value(&items[i], &x, depth + 1);
            add_next_index_zval(out, &x);
        }
        return;
    }
    }
    ZVAL_NULL(out);
}

PHP_FUNCTION(za_v_init___UNIT__) {
    char *path;
    size_t len;
    ZEND_PARSE_PARAMETERS_START(1, 1)
        Z_PARAM_STRING(path, len)
    ZEND_PARSE_PARAMETERS_END();
    (void)len;
    void *h = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    za_call_v = h ? (ZaCallV)dlsym(h, "za_call_v") : NULL;
    RETURN_BOOL(za_call_v != NULL);
}

PHP_FUNCTION(za_v_call___UNIT__) {
    zend_long id;
    HashTable *args;
    zval *rc;
    ZEND_PARSE_PARAMETERS_START(3, 3)
        Z_PARAM_LONG(id)
        Z_PARAM_ARRAY_HT(args)
        Z_PARAM_ZVAL(rc)
    ZEND_PARSE_PARAMETERS_END();
    if (!za_call_v || !zend_array_is_list(args)) {
        ZEND_TRY_ASSIGN_REF_LONG(rc, 3);
        RETURN_NULL();
    }
    uint32_t n = zend_hash_num_elements(args);
    size_t need = (size_t)n + 1;
    zval *x;
    ZEND_HASH_FOREACH_VAL(args, x) {
        if (za_count(x, 0, &need) != 0) {
            ZEND_TRY_ASSIGN_REF_LONG(rc, 3);
            RETURN_NULL();
        }
    } ZEND_HASH_FOREACH_END();
    if (need > za_cap) {
        size_t cap = need < 64 ? 64 : need * 2;
        ZaArg *p = realloc(za_recs, cap * sizeof *p);
        if (!p) {
            ZEND_TRY_ASSIGN_REF_LONG(rc, -1);
            RETURN_NULL();
        }
        za_recs = p;
        za_cap = cap;
    }
    za_used = (size_t)n + 1;
    uint32_t i = 0;
    ZEND_HASH_FOREACH_VAL(args, x) {
        if (za_put(x, &za_recs[i++]) != 0) {
            ZEND_TRY_ASSIGN_REF_LONG(rc, 3);
            RETURN_NULL();
        }
    } ZEND_HASH_FOREACH_END();
    ZaArg *out = &za_recs[n];
    int32_t r = za_call_v((uint32_t)id, za_recs, n, out);
    ZEND_TRY_ASSIGN_REF_LONG(rc, r);
    if (r == 0) {
        za_value(out, return_value, 0);
        return;
    }
    if (r == 1 || r == 2) RETURN_STRINGL((const char *)(uintptr_t)out->a, (size_t)out->n);
    RETURN_NULL();
}

ZEND_BEGIN_ARG_INFO_EX(za_arginfo_init, 0, 0, 1)
    ZEND_ARG_INFO(0, lib)
ZEND_END_ARG_INFO()

ZEND_BEGIN_ARG_INFO_EX(za_arginfo_call, 0, 0, 3)
    ZEND_ARG_INFO(0, id)
    ZEND_ARG_INFO(0, args)
    ZEND_ARG_INFO(1, rc)
ZEND_END_ARG_INFO()

static const zend_function_entry za_functions[] = {
    PHP_FE(za_v_init___UNIT__, za_arginfo_init)
    PHP_FE(za_v_call___UNIT__, za_arginfo_call)
    PHP_FE_END
};

zend_module_entry za___UNIT___module_entry = {
    STANDARD_MODULE_HEADER,
    "za___UNIT__",
    za_functions,
    NULL, NULL, NULL, NULL, NULL,
    "1",
    STANDARD_MODULE_PROPERTIES
};

ZEND_GET_MODULE(za___UNIT__)
