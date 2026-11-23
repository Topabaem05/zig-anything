// zig-anything wrapper for unit "__UNIT__". Generated; do not edit.
//
// Static methods with the original signatures that call the Zig port
// through JNI (libza___UNIT___jni) and za_call. Environment:
//   ZIG_ANYTHING_LIB___UNITENV__=path   use another build of the JNI library
package zigport;

import java.nio.charset.StandardCharsets;
import java.util.Map;

public final class ZigPort {
    private ZigPort() {}

    static {
        String p = System.getenv("ZIG_ANYTHING_LIB___UNITENV__");
        if (p == null || p.isEmpty()) p = java.nio.file.Path.of(__JNI_LIB__).toAbsolutePath().toString();
        System.load(p);
    }

    private static native byte[] call0(byte[] name, byte[] args);

    static Object call(String name, Object[] args) {
        StringBuilder sb = new StringBuilder("[");
        for (int i = 0; i < args.length; i++) {
            if (i > 0) sb.append(',');
            sb.append(ZaJson.enc(args[i]));
        }
        sb.append(']');
        byte[] res = call0(name.getBytes(StandardCharsets.UTF_8), sb.toString().getBytes(StandardCharsets.UTF_8));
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
