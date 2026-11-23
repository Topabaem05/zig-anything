/* zig-anything JNI shim for unit "__UNIT__". Generated; do not edit.
 * Forwards zigport.ZigPort.call0(name, args) to za_call in lib__LIB_BASE__. */
#include <jni.h>
#include <stddef.h>

extern char *za_call(const char *name, size_t name_len, const char *args, size_t args_len, size_t *out_len);
extern void za_free(char *ptr, size_t len);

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
