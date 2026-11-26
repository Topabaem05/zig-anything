/* zig-anything JNI shim for unit "__UNIT__". Generated; do not edit.
 * Forwards zigport.ZigPort's native methods to the C ABI of lib__LIB_BASE__:
 * call0 -> za_call (by name), callId -> za_call_id (by index, tagged result),
 * and the za_fn_* / za_stats* helpers. */
#include <jni.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>

extern char *za_call(const char *name, size_t name_len, const char *args, size_t args_len, size_t *out_len);
extern void za_free(char *ptr, size_t len);
extern int32_t za_call_id(uint32_t id, const char *args, uint32_t args_len, char *out, uint32_t out_cap);
extern uint32_t za_fetch_tagged(char *out, uint32_t out_cap);
extern uint32_t za_fn_count(void);
extern int32_t za_fn_name(uint32_t i, char *out, uint32_t cap);
extern void za_stats(uint64_t *out);
extern void za_stats_reset(void);

JNIEXPORT jbyteArray JNICALL Java_zigport_ZigPort_call0(JNIEnv *env, jclass cls, jbyteArray name, jbyteArray args) {
    (void)cls;
    jsize nl = (*env)->GetArrayLength(env, name);
    jsize al = (*env)->GetArrayLength(env, args);
    jbyte *n = (*env)->GetByteArrayElements(env, name, NULL);
    jbyte *a = (*env)->GetByteArrayElements(env, args, NULL);
    size_t out_len = 0;
    char *r = za_call((const char *)n, (size_t)nl, (const char *)a, (size_t)al, &out_len);
    (*env)->ReleaseByteArrayElements(env, name, n, JNI_ABORT);
    (*env)->ReleaseByteArrayElements(env, args, a, JNI_ABORT);
    if (r == NULL) return NULL;
    jbyteArray out = (*env)->NewByteArray(env, (jsize)out_len);
    if (out != NULL) (*env)->SetByteArrayRegion(env, out, 0, (jsize)out_len, (const jbyte *)r);
    za_free(r, out_len);
    return out;
}

/* Result buffer reused by each thread; larger results are fetched once. */
static _Thread_local char za_buf[1 << 16];

JNIEXPORT jbyteArray JNICALL Java_zigport_ZigPort_callId(JNIEnv *env, jclass cls, jint id, jbyteArray args) {
    (void)cls;
    jsize al = (*env)->GetArrayLength(env, args);
    void *a = (*env)->GetPrimitiveArrayCritical(env, args, NULL);
    if (a == NULL) return NULL;
    int32_t n = za_call_id((uint32_t)id, (const char *)a, (uint32_t)al, za_buf, (uint32_t)sizeof za_buf);
    (*env)->ReleasePrimitiveArrayCritical(env, args, a, JNI_ABORT);
    if (n == INT32_MIN) return NULL;
    char *src = za_buf;
    char *heap = NULL;
    if (n < 0) {
        heap = malloc((size_t)(-(int64_t)n));
        if (heap == NULL) return NULL;
        n = (int32_t)za_fetch_tagged(heap, (uint32_t)(-(int64_t)n));
        src = heap;
    }
    jbyteArray out = (*env)->NewByteArray(env, (jsize)n);
    if (out != NULL) (*env)->SetByteArrayRegion(env, out, 0, (jsize)n, (const jbyte *)src);
    free(heap);
    return out;
}

JNIEXPORT jint JNICALL Java_zigport_ZigPort_fnCount(JNIEnv *env, jclass cls) {
    (void)env;
    (void)cls;
    return (jint)za_fn_count();
}

JNIEXPORT jstring JNICALL Java_zigport_ZigPort_fnName(JNIEnv *env, jclass cls, jint i) {
    (void)cls;
    char buf[512];
    int32_t n = za_fn_name((uint32_t)i, buf, (uint32_t)sizeof buf - 1);
    if (n < 0) return NULL;
    buf[n] = 0;
    return (*env)->NewStringUTF(env, buf);
}

JNIEXPORT void JNICALL Java_zigport_ZigPort_stats0(JNIEnv *env, jclass cls, jlongArray out) {
    (void)cls;
    uint64_t s[5];
    za_stats(s);
    jlong v[5];
    for (int i = 0; i < 5; i++) v[i] = (jlong)s[i];
    (*env)->SetLongArrayRegion(env, out, 0, 5, v);
}

JNIEXPORT void JNICALL Java_zigport_ZigPort_statsReset0(JNIEnv *env, jclass cls) {
    (void)env;
    (void)cls;
    za_stats_reset();
}

/* ---- typed calls (za_call_v). ZigPort writes the arguments (ZaArg records,
 * then UTF-16 text and number lists) into a direct ByteBuffer; the result
 * comes back flattened into the same buffer: records in preorder, text
 * bytes after their record (padded to 8), list items after theirs. */
typedef struct { uint32_t tag; uint32_t pad; uint64_t a; uint64_t n; } ZaArg;
extern int32_t za_call_v(uint32_t id, const ZaArg *args, uint32_t n, ZaArg *out);

static _Thread_local ZaArg za_last;
static _Thread_local int32_t za_last_rc;

static uint64_t za_flat_size(const ZaArg *x, int depth) {
    uint64_t n = 24;
    if (depth > 64) return n;
    if (x->tag == 5) n += (x->n + 7) & ~(uint64_t)7;
    if (x->tag == 7 || x->tag == 10) {
        const ZaArg *it = (const ZaArg *)(uintptr_t)x->a;
        for (uint64_t i = 0; i < x->n; i++) n += za_flat_size(&it[i], depth + 1);
    }
    return n;
}

static char *za_flat_write(char *p, const ZaArg *x, int depth) {
    ZaArg *r = (ZaArg *)p;
    *r = *x;
    p += 24;
    if (depth > 64) return p;
    if (x->tag == 5) {
        for (uint64_t i = 0; i < x->n; i++) p[i] = ((const char *)(uintptr_t)x->a)[i];
        p += (x->n + 7) & ~(uint64_t)7;
    }
    if (x->tag == 7 || x->tag == 10) {
        const ZaArg *it = (const ZaArg *)(uintptr_t)x->a;
        for (uint64_t i = 0; i < x->n; i++) p = za_flat_write(p, &it[i], depth + 1);
    }
    return p;
}

/* Writes the last result into the buffer: returns its code, or -(size
 * needed) when the buffer is too small (then call refetch with a larger one). */
static jint za_put_result(jlong base, jlong cap) {
    if (za_last_rc == 3 || za_last_rc < 0) return za_last_rc;
    uint64_t need = za_flat_size(&za_last, 0);
    if (need > (uint64_t)cap) return -(jint)(need > 0x7fffff00 ? 0x7fffff00 : need) - 2;
    za_flat_write((char *)(intptr_t)base, &za_last, 0);
    return za_last_rc;
}

JNIEXPORT jint JNICALL Java_zigport_ZigPort_callV(JNIEnv *env, jclass cls, jint id, jint n, jlong base, jlong cap) {
    (void)env;
    (void)cls;
    za_last_rc = za_call_v((uint32_t)id, (const ZaArg *)(intptr_t)base, (uint32_t)n, &za_last);
    return za_put_result(base, cap);
}

JNIEXPORT jint JNICALL Java_zigport_ZigPort_refetch(JNIEnv *env, jclass cls, jlong base, jlong cap) {
    (void)env;
    (void)cls;
    return za_put_result(base, cap);
}

JNIEXPORT jlong JNICALL Java_zigport_ZigPort_address(JNIEnv *env, jclass cls, jobject buf) {
    (void)cls;
    return (jlong)(intptr_t)(*env)->GetDirectBufferAddress(env, buf);
}
