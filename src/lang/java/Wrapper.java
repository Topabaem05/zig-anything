// zig-anything wrapper for unit "__UNIT__". Generated; do not edit.
//
// Static methods with the original signatures that call the Zig port
// through JNI (libza___UNIT___jni). Numbers, booleans, strings and arrays of
// numbers cross typed (za_call_v, arguments in a direct ByteBuffer); other
// values as codec JSON (za_call_id by function index when the library's
// function order matches, else za_call by name). Both give the same results
// and exceptions. Environment:
//   ZIG_ANYTHING_LIB___UNITENV__=path   use another build of the JNI library
//   ZIG_ANYTHING_TYPED=0                keep every call on JSON
package zigport;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.LinkedHashMap;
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
    private static native int callV(int id, int n, long base, long cap);
    private static native int refetch(long base, long cap);
    private static native long address(ByteBuffer buf);

    /** Function names in bridge.zig order (checked against za_fn_name). */
    private static final String[] NAMES = {__NAMES__};
    private static final boolean FAST = checkIds();
    private static final boolean TYPED = FAST && !"0".equals(System.getenv("ZIG_ANYTHING_TYPED")) && typedLinks();

    private static boolean typedLinks() {
        try {
            address(ByteBuffer.allocateDirect(8));
            return true;
        } catch (UnsatisfiedLinkError e) {
            return false;
        }
    }

    /** One thread's buffer for typed calls: n ZaArg records (24 bytes), then
     *  UTF-16 text and number lists; the result comes back in it too. */
    static final class Za {
        private static final ThreadLocal<Za> LOCAL = ThreadLocal.withInitial(Za::new);
        private static final long SAFE = 1L << 53;
        ByteBuffer buf;
        long base;
        int off;
        int n;
        int rc;
        int pos;

        Za() { grow(1 << 16); }

        private void grow(int cap) {
            buf = ByteBuffer.allocateDirect(cap).order(ByteOrder.nativeOrder());
            base = address(buf);
        }

        static Za begin(int n, int data) {
            Za z = LOCAL.get();
            int need = 24 * n + data;
            if (need > z.buf.capacity()) z.grow(Math.max(need, 2 * z.buf.capacity()));
            z.n = n;
            z.off = 24 * n;
            return z;
        }

        private void rec(int i, int tag, long a, long len) {
            int o = 24 * i;
            buf.putInt(o, tag);
            buf.putInt(o + 4, 0);
            buf.putLong(o + 8, a);
            buf.putLong(o + 16, len);
        }

        Za i64(int i, long v) { rec(i, 2, v, 0); return this; }
        Za f64(int i, double v) { rec(i, 4, Double.doubleToRawLongBits(v), 0); return this; }
        Za bool(int i, boolean v) { rec(i, 1, v ? 1 : 0, 0); return this; }
        Za nul(int i) { rec(i, 0, 0, 0); return this; }

        private int data(int bytes) {
            off = (off + 7) & ~7;
            int o = off;
            off += bytes;
            return o;
        }

        Za str(int i, String s) {
            if (s == null) return nul(i);
            int o = data(2 * s.length());
            for (int k = 0; k < s.length(); k++) buf.putChar(o + 2 * k, s.charAt(k));
            rec(i, 6, base + o, s.length());
            return this;
        }

        Za ints(int i, int[] xs) {
            if (xs == null) return nul(i);
            int o = data(8 * xs.length);
            for (int k = 0; k < xs.length; k++) buf.putLong(o + 8 * k, xs[k]);
            rec(i, 9, base + o, xs.length);
            return this;
        }

        Za longs(int i, long[] xs) {
            if (xs == null) return nul(i);
            int o = data(8 * xs.length);
            for (int k = 0; k < xs.length; k++) buf.putLong(o + 8 * k, xs[k]);
            rec(i, 9, base + o, xs.length);
            return this;
        }

        Za doubles(int i, double[] xs) {
            if (xs == null) return nul(i);
            int o = data(8 * xs.length);
            for (int k = 0; k < xs.length; k++) buf.putDouble(o + 8 * k, xs[k]);
            rec(i, 8, base + o, xs.length);
            return this;
        }

        /** Runs function `id`: 0 typed result, 1 error, 2 JSON result, 3 use the JSON path. */
        int call(int id) {
            int r = callV(id, n, base, buf.capacity());
            if (r < -1) {
                grow(Math.max(-r - 2, 2 * buf.capacity()));
                r = refetch(base, buf.capacity());
            }
            if (r == -1) throw new OutOfMemoryError("zig-anything: za_call_v ran out of memory");
            rc = r;
            pos = 0;
            return r;
        }

        int tag() { return buf.getInt(0); }
        long a() { return buf.getLong(8); }
        boolean intIn(long lo, long hi) { return buf.getInt(0) == 2 && buf.getLong(8) >= lo && buf.getLong(8) <= hi; }
        boolean real() {
            int t = buf.getInt(0);
            return t == 4 || (t == 2 && Math.abs(buf.getLong(8)) <= SAFE);
        }
        double asReal() {
            if (buf.getInt(0) != 4) return (double) buf.getLong(8);
            double d = Double.longBitsToDouble(buf.getLong(8));
            return Double.isNaN(d) ? Double.NaN : d;
        }

        private String text(int at) {
            int len = (int) buf.getLong(at + 16);
            byte[] b = new byte[len];
            buf.get(at + 24, b, 0, len);
            return new String(b, StandardCharsets.UTF_8);
        }

        String string() { return text(0); }

        /** A list result of integers in [lo, hi] (or exact doubles), read
         *  directly; null sends it through value() (same answer or exception). */
        private int listLen() {
            if (rc != 0 || buf.getInt(0) != 7) return -1;
            return (int) buf.getLong(16);
        }

        int[] intsOut() {
            int n = listLen();
            if (n < 0) return null;
            int[] out = new int[n];
            for (int k = 0; k < n; k++) {
                int o = 24 + 24 * k;
                long v = buf.getLong(o + 8);
                if (buf.getInt(o) != 2 || v < Integer.MIN_VALUE || v > Integer.MAX_VALUE) return null;
                out[k] = (int) v;
            }
            return out;
        }

        long[] longsOut() {
            int n = listLen();
            if (n < 0) return null;
            long[] out = new long[n];
            for (int k = 0; k < n; k++) {
                int o = 24 + 24 * k;
                if (buf.getInt(o) != 2) return null;
                out[k] = buf.getLong(o + 8);
            }
            return out;
        }

        double[] doublesOut() {
            int n = listLen();
            if (n < 0) return null;
            double[] out = new double[n];
            for (int k = 0; k < n; k++) {
                int o = 24 + 24 * k;
                int t = buf.getInt(o);
                long a = buf.getLong(o + 8);
                if (t == 4) {
                    double d = Double.longBitsToDouble(a);
                    out[k] = Double.isNaN(d) ? Double.NaN : d;
                } else if (t == 2 && Math.abs(a) <= SAFE) out[k] = a;
                else return null;
            }
            return out;
        }

        /** The value ZaJson.parse gives for the codec text of the result. */
        private Object read() {
            int at = pos;
            int t = buf.getInt(at);
            long a = buf.getLong(at + 8);
            long len = buf.getLong(at + 16);
            pos += 24;
            switch (t) {
                case 0: return null;
                case 1: return a != 0;
                case 2: return a > SAFE || a < -SAFE ? marker("$int", Long.toString(a)) : (Object) a;
                case 3: return Long.compareUnsigned(a, SAFE) > 0 ? marker("$int", Long.toUnsignedString(a)) : (Object) a;
                case 4: {
                    double d = Double.longBitsToDouble(a);
                    if (Double.isNaN(d)) return marker("$nan", 1L);
                    if (Double.isInfinite(d)) return marker("$inf", d > 0 ? 1L : -1L);
                    if (d == 0 && 1 / d < 0) return marker("$negzero", 1L);
                    return d;
                }
                case 5: {
                    String s = text(at);
                    pos += (int) ((len + 7) & ~7L);
                    return s;
                }
                case 7, 10: {
                    List<Object> l = new ArrayList<>((int) len);
                    for (long k = 0; k < len; k++) l.add(read());
                    return t == 10 ? marker("$tuple", l) : l;
                }
                default: throw new IllegalStateException("zig-anything: bad typed result");
            }
        }

        private static Map<String, Object> marker(String k, Object v) {
            Map<String, Object> m = new LinkedHashMap<>();
            m.put(k, v);
            return m;
        }

        /** The result as the JSON path's call() returns it (or its exception). */
        Object value() {
            if (rc == 0) return read();
            Object v = ZaJson.parse(string());
            if (rc == 2) return v;
            @SuppressWarnings("unchecked")
            Map<String, Object> e = (Map<String, Object>) v;
            throw ZaJson.error((String) e.get("type"), (String) e.get("message"));
        }
    }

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
