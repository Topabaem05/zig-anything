/* zig-anything native calls for Ruby unit "__UNIT__". Generated; do not edit.
 *
 * ZaNative___UNIT__.call(id, args) converts Ruby values to za_call_v records
 * in C (no JSON, no Fiddle per call) and the typed result back to Ruby, as
 * the codec would give it. Anything else returns a Miss whose `rc` and
 * `text` say why: 1 an error (text: {"type","message"} JSON), 2 a result as
 * JSON text, 3 an argument the codec sends as a marker (the wrapper then
 * calls through JSON). A Miss per call: another thread may run before the
 * caller reads it. The wrapper hands over za_call_v's address (init), so this library
 * does not link against the port. Built for the Ruby it was compiled with;
 * any other Ruby keeps the JSON path. */
#include <ruby.h>
#include <ruby/encoding.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>

typedef struct { uint32_t tag; uint32_t pad; uint64_t a; uint64_t n; } ZaArg;
typedef int32_t (*ZaCallV)(uint32_t id, const ZaArg *args, uint32_t n, ZaArg *out);

static ZaCallV za_call_v;
static VALUE za_miss_class;
static ID za_id_rc, za_id_text;

/* Records for the arguments and their list items; Ruby code runs under the
 * GVL and the call does not release it, so one buffer serves all threads. */
static ZaArg *za_recs;
static size_t za_cap;
static size_t za_used;

enum { ZA_OK = 0, ZA_NOT_TYPED = -1 };

static int za_count(VALUE v, int depth, size_t *n) {
    if (depth > 32) return ZA_NOT_TYPED;
    if (TYPE(v) == T_ARRAY) {
        long len = RARRAY_LEN(v);
        *n += (size_t)len;
        for (long i = 0; i < len; i++)
            if (za_count(RARRAY_AREF(v, i), depth + 1, n) != ZA_OK) return ZA_NOT_TYPED;
    }
    return ZA_OK;
}

/* Text the codec sends as a plain JSON string: UTF-8 or US-ASCII with valid
 * bytes, or binary that is all ASCII. Other text is a $bytes marker or gets
 * transcoded, so it keeps the JSON path. */
static int za_plain_text(VALUE s) {
    int idx = rb_enc_get_index(s);
    int cr = rb_enc_str_coderange(s);
    if (idx == rb_utf8_encindex()) return cr == ENC_CODERANGE_7BIT || cr == ENC_CODERANGE_VALID;
    if (idx == rb_usascii_encindex() || idx == rb_ascii8bit_encindex()) return cr == ENC_CODERANGE_7BIT;
    return 0;
}

static int za_arg(VALUE v, ZaArg *r, int depth) {
    memset(r, 0, sizeof *r);
    switch (TYPE(v)) {
    case T_NIL: r->tag = 0; return ZA_OK;
    case T_TRUE: r->tag = 1; r->a = 1; return ZA_OK;
    case T_FALSE: r->tag = 1; return ZA_OK;
    case T_FIXNUM: r->tag = 2; r->a = (uint64_t)(int64_t)FIX2LONG(v); return ZA_OK;
    case T_BIGNUM: {
        int64_t x;
        int s = rb_integer_pack(v, &x, 1, sizeof x, 0, INTEGER_PACK_LSWORD_FIRST | INTEGER_PACK_NATIVE_BYTE_ORDER | INTEGER_PACK_2COMP);
        if (s >= -1 && s <= 1) { r->tag = 2; r->a = (uint64_t)x; return ZA_OK; }
        if (s > 0) {
            uint64_t u;
            if (rb_integer_pack(v, &u, 1, sizeof u, 0, INTEGER_PACK_LSWORD_FIRST | INTEGER_PACK_NATIVE_BYTE_ORDER) == 1) { r->tag = 3; r->a = u; return ZA_OK; }
        }
        return ZA_NOT_TYPED;
    }
    case T_FLOAT: {
        double d = RFLOAT_VALUE(v);
        r->tag = 4;
        memcpy(&r->a, &d, sizeof d);
        return ZA_OK;
    }
    case T_STRING:
        if (!za_plain_text(v)) return ZA_NOT_TYPED;
        r->tag = 5;
        r->a = (uint64_t)(uintptr_t)RSTRING_PTR(v);
        r->n = (uint64_t)RSTRING_LEN(v);
        return ZA_OK;
    case T_ARRAY: {
        long len = RARRAY_LEN(v);
        ZaArg *items = za_recs + za_used;
        za_used += (size_t)len;
        for (long i = 0; i < len; i++)
            if (za_arg(RARRAY_AREF(v, i), &items[i], depth + 1) != ZA_OK) return ZA_NOT_TYPED;
        r->tag = 7;
        r->a = (uint64_t)(uintptr_t)items;
        r->n = (uint64_t)len;
        return ZA_OK;
    }
    default: return ZA_NOT_TYPED;
    }
}

static VALUE za_value(const ZaArg *r, int depth) {
    switch (r->tag) {
    case 0: return Qnil;
    case 1: return r->a ? Qtrue : Qfalse;
    case 2: return LL2NUM((long long)(int64_t)r->a);
    case 3: return ULL2NUM((unsigned long long)r->a);
    case 4: {
        double d;
        memcpy(&d, &r->a, sizeof d);
        return DBL2NUM(isnan(d) ? NAN : d);
    }
    case 5: return rb_utf8_str_new((const char *)(uintptr_t)r->a, (long)r->n);
    case 7:
    case 10: {
        VALUE a = rb_ary_new_capa((long)r->n);
        const ZaArg *items = (const ZaArg *)(uintptr_t)r->a;
        for (uint64_t i = 0; i < r->n && depth < 64; i++) rb_ary_push(a, za_value(&items[i], depth + 1));
        return a;
    }
    }
    rb_raise(rb_eRuntimeError, "zig-anything: bad typed result");
    return Qnil;
}

static VALUE za_init(VALUE self, VALUE addr) {
    (void)self;
    za_call_v = (ZaCallV)(uintptr_t)NUM2ULL(addr);
    return Qtrue;
}

static VALUE za_miss(int32_t rc, VALUE text) {
    VALUE m = rb_obj_alloc(za_miss_class);
    rb_ivar_set(m, za_id_rc, INT2NUM(rc));
    rb_ivar_set(m, za_id_text, text);
    return m;
}

static VALUE za_call(VALUE self, VALUE vid, VALUE args) {
    (void)self;
    Check_Type(args, T_ARRAY);
    long n = RARRAY_LEN(args);
    size_t need = (size_t)n + 1;
    for (long i = 0; i < n; i++)
        if (za_count(RARRAY_AREF(args, i), 0, &need) != ZA_OK) return za_miss(3, Qnil);
    if (need > za_cap) {
        size_t cap = need < 64 ? 64 : need * 2;
        ZaArg *p = realloc(za_recs, cap * sizeof *p);
        if (!p) rb_raise(rb_eNoMemError, "zig-anything: out of memory");
        za_recs = p;
        za_cap = cap;
    }
    za_used = (size_t)n + 1;
    for (long i = 0; i < n; i++)
        if (za_arg(RARRAY_AREF(args, i), &za_recs[i], 0) != ZA_OK) return za_miss(3, Qnil);
    ZaArg *out = &za_recs[n];
    int32_t rc = za_call_v((uint32_t)NUM2UINT(vid), za_recs, (uint32_t)n, out);
    RB_GC_GUARD(args);
    if (rc == 0) return za_value(out, 0);
    if (rc == 1 || rc == 2) return za_miss(rc, rb_utf8_str_new((const char *)(uintptr_t)out->a, (long)out->n));
    return za_miss(rc, Qnil);
}

void Init_za_rb___UNIT__(void) {
    VALUE m = rb_define_module("ZaNative___UNIT__");
    za_id_rc = rb_intern2("@rc", 3);
    za_id_text = rb_intern2("@text", 5);
    za_miss_class = rb_define_class_under(m, "Miss", rb_cObject);
    rb_define_attr(za_miss_class, "rc", 1, 0);
    rb_define_attr(za_miss_class, "text", 1, 0);
    rb_define_module_function(m, "init", za_init, 1);
    rb_define_module_function(m, "call", za_call, 2);
}
