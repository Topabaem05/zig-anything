// zig-anything wrapper for unit "__UNIT__". Generated; do not edit.
//
// Static methods with the original signatures that call the Zig port
// through JNI (libza___UNIT___jni): za_call_id by function index when the
// library's function order matches, else za_call by name. Environment:
//   ZIG_ANYTHING_LIB___UNITENV__=path   use another build of the JNI library
package zigport;

import java.nio.charset.StandardCharsets;
import java.util.List;
import java.util.Map;

public final class ZigPort {
    private ZigPort() {}

    static {
        String p = System.getenv("ZIG_ANYTHING_LIB___UNITENV__");
        if (p == null || p.isEmpty()) p = java.nio.file.Path.of(__JNI_LIB__).toAbsolutePath().toString();
        System.load(p);
    }

    private static native byte[] call0(byte[] name, byte[] args);
    private static native byte[] callId(int id, byte[] args);
    private static native int fnCount();
    private static native String fnName(int i);
    private static native void stats0(long[] out);
    private static native void statsReset0();

    /** Function names in bridge.zig order (checked against za_fn_name). */
    private static final String[] NAMES = {__NAMES__};
    private static final boolean FAST = checkIds();

    private static boolean checkIds() {
        try {
            if (fnCount() != NAMES.length) return false;
            for (int i = 0; i < NAMES.length; i++) if (!NAMES[i].equals(fnName(i))) return false;
            return true;
        } catch (UnsatisfiedLinkError e) {
            return false;
        }
    }

    /** The port's native memory counters: calls, allocations, bytes allocated,
     *  live bytes, peak live bytes (za_stats). Used by `zig-anything bench`. */
    public static long[] zaStats() {
        long[] s = new long[5];
        stats0(s);
        return s;
    }

    /** True when calls use za_call_id (the library's function order matched). */
    public static boolean zaFastPath() {
        return FAST;
    }

    /** Frees this thread's scratch memory and starts a new measurement. */
    public static void zaStatsReset() {
        statsReset0();
    }

    static Object call(int id, String name, Object[] args) {
        StringBuilder sb = new StringBuilder("[");
        for (int i = 0; i < args.length; i++) {
            if (i > 0) sb.append(',');
            sb.append(ZaJson.enc(args[i]));
        }
        sb.append(']');
        byte[] payload = sb.toString().getBytes(StandardCharsets.UTF_8);
        if (FAST) {
            byte[] res = callId(id, payload);
            if (res == null || res.length == 0) throw new OutOfMemoryError("zig-anything: za_call_id ran out of memory");
            Object v = ZaJson.parse(new String(res, 1, res.length - 1, StandardCharsets.UTF_8));
            if (res[0] == 'o') return v;
            @SuppressWarnings("unchecked")
            Map<String, Object> e = (Map<String, Object>) v;
            throw ZaJson.error((String) e.get("type"), (String) e.get("message"));
        }
        byte[] res = call0(name.getBytes(StandardCharsets.UTF_8), payload);
        if (res == null) throw new OutOfMemoryError("zig-anything: za_call returned no result");
        @SuppressWarnings("unchecked")
        Map<String, Object> m = (Map<String, Object>) ZaJson.parse(new String(res, StandardCharsets.UTF_8));
        if (m.containsKey("ok")) return m.get("ok");
        @SuppressWarnings("unchecked")
        Map<String, Object> e = (Map<String, Object>) m.get("err");
        throw ZaJson.error((String) e.get("type"), (String) e.get("message"));
    }

    // ---- generated methods
__FUNCS__
}
