// zig-anything Java driver. Generated; do not edit.
//
//   java Driver original <unit.json>   JSONL requests on stdin -> outcomes
//   java Driver port <unit.json>       same, through zigport.ZigPort
//   java Driver bench <unit.json> <cases.jsonl> <ms>   time both, one bench@1 line
import java.io.BufferedReader;
import java.io.InputStreamReader;
import java.io.PrintStream;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;
import java.lang.reflect.Modifier;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.TreeMap;
import zigport.ZaJson;

public class Driver {
    static String quote(String s) {
        StringBuilder sb = new StringBuilder();
        ZaJsonAccess.str(sb, s == null ? "" : s);
        return sb.toString();
    }

    static String bench(String module, String casesPath, int minMs) throws Exception {
        return Bench.run(module, casesPath, minMs);
    }

    public static void main(String[] args) throws Exception {
        String mode = args[0];
        @SuppressWarnings("unchecked")
        Map<String, Object> unit = (Map<String, Object>) ZaJson.parse(Files.readString(Path.of(args[1])));
        String className = mode.equals("port") ? "zigport.ZigPort" : (String) unit.get("module");
        PrintStream out = new PrintStream(new java.io.FileOutputStream(java.io.FileDescriptor.out), false, StandardCharsets.UTF_8);
        // Output of the unit must not reach the protocol stream.
        System.setOut(new PrintStream(java.io.OutputStream.nullOutputStream()));
        if (mode.equals("bench")) {
            out.println(bench((String) unit.get("module"), args[2], Integer.parseInt(args[3])));
            out.flush();
            return;
        }
        Class<?> cls = Class.forName(className);
        BufferedReader in = new BufferedReader(new InputStreamReader(System.in, StandardCharsets.UTF_8));
        String line;
        while ((line = in.readLine()) != null) {
            if (line.isBlank()) continue;
            @SuppressWarnings("unchecked")
            Map<String, Object> req = (Map<String, Object>) ZaJson.parse(line);
            String fn = (String) req.get("fn");
            List<?> a = (List<?>) req.get("args");
            out.println(call(cls, fn, a));
        }
        out.flush();
    }

    static String call(Class<?> cls, String fn, List<?> a) {
        Method m = null;
        for (Method x : cls.getMethods()) {
            if (x.getName().equals(fn) && Modifier.isStatic(x.getModifiers()) && x.getParameterCount() == a.size()) { m = x; break; }
        }
        if (m == null) return "{\"err\":{\"type\":\"ZartUnknownFunction\",\"message\":" + quote(fn) + "}}";
        Object[] vals = new Object[a.size()];
        java.lang.reflect.Type[] types = m.getGenericParameterTypes();
        for (int i = 0; i < vals.length; i++) {
            try {
                vals[i] = ZaJson.decode(a.get(i), types[i]);
            } catch (RuntimeException e) {
                return "{\"err\":{\"type\":\"TypeError\",\"message\":" + quote("argument " + (i + 1) + ": " + e.getMessage()) + "}}";
            }
        }
        try {
            Object r = m.invoke(null, vals);
            return "{\"ok\":" + ZaJson.enc(m.getReturnType() == void.class ? null : r) + "}";
        } catch (InvocationTargetException e) {
            Throwable c = e.getCause();
            String type = c instanceof ZaJson.ZigPortException z ? z.type : c.getClass().getSimpleName();
            return "{\"err\":{\"type\":" + quote(type) + ",\"message\":" + quote(c.getMessage()) + "}}";
        } catch (IllegalAccessException e) {
            return "{\"err\":{\"type\":\"IllegalAccessException\",\"message\":" + quote(e.getMessage()) + "}}";
        }
    }
}

/** Bench mode: times the original class and zigport.ZigPort per function. */
final class Bench {
    static Method find(Class<?> cls, String fn, int argc) {
        for (Method x : cls.getMethods()) {
            if (x.getName().equals(fn) && Modifier.isStatic(x.getModifiers()) && x.getParameterCount() == argc) return x;
        }
        return null;
    }

    static void pass(Method m, List<Object[]> calls) {
        for (Object[] c : calls) {
            try {
                m.invoke(null, c);
            } catch (ReflectiveOperationException | RuntimeException e) {
                // Recorded errors are part of the work; ignore them here.
            }
        }
    }

    /** Bytes the current thread allocated so far, or -1 without the HotSpot MXBean. */
    static long allocated() {
        try {
            return ((com.sun.management.ThreadMXBean) java.lang.management.ManagementFactory.getThreadMXBean()).getCurrentThreadAllocatedBytes();
        } catch (RuntimeException | LinkageError e) {
            return -1;
        }
    }

    static String run(String module, String casesPath, int minMs) throws Exception {
        Class<?> orig = Class.forName(module);
        Class<?> port = Class.forName("zigport.ZigPort");
        Method stats = port.getMethod("zaStats");
        Method reset = port.getMethod("zaStatsReset");
        TreeMap<String, List<List<?>>> byFn = new TreeMap<>();
        for (String line : Files.readAllLines(Path.of(casesPath), StandardCharsets.UTF_8)) {
            if (line.isBlank()) continue;
            @SuppressWarnings("unchecked")
            Map<String, Object> c = (Map<String, Object>) ZaJson.parse(line);
            if (Boolean.TRUE.equals(c.get("flaky"))) continue;
            byFn.computeIfAbsent((String) c.get("fn"), k -> new ArrayList<>()).add((List<?>) c.get("args"));
        }
        StringBuilder sb = new StringBuilder("{\"schema\":\"zig-anything/bench@1\",\"functions\":[");
        boolean firstRow = true;
        for (Map.Entry<String, List<List<?>>> e : byFn.entrySet()) {
            String fn = e.getKey();
            int argc = e.getValue().get(0).size();
            Method[] ms = {find(orig, fn, argc), find(port, fn, argc)};
            if (ms[0] == null || ms[1] == null) continue;
            if (!firstRow) sb.append(',');
            firstRow = false;
            sb.append("{\"fn\":").append(Driver.quote(fn)).append(",\"calls\":").append(e.getValue().size());
            String[] sides = {"original", "port"};
            for (int s = 0; s < 2; s++) {
                Method m = ms[s];
                java.lang.reflect.Type[] types = m.getGenericParameterTypes();
                List<Object[]> calls = new ArrayList<>();
                for (List<?> a : e.getValue()) {
                    try {
                        Object[] vals = new Object[a.size()];
                        for (int i = 0; i < vals.length; i++) vals[i] = ZaJson.decode(a.get(i), types[i]);
                        calls.add(vals);
                    } catch (RuntimeException ex) {
                        // Arguments this signature cannot take are skipped.
                    }
                }
                int n = Math.max(1, calls.size());
                // Warm up the JIT before timing.
                long warm = System.nanoTime() + Math.max(1, minMs / 4) * 1_000_000L;
                do pass(m, calls); while (System.nanoTime() < warm);
                long rounds = 0, start = System.nanoTime(), elapsed;
                do {
                    pass(m, calls);
                    rounds++;
                    elapsed = System.nanoTime() - start;
                } while (elapsed < minMs * 1_000_000L);
                sb.append(",\"").append(sides[s]).append("_ns\":").append(elapsed / (rounds * n));
                long a0 = allocated();
                pass(m, calls);
                long a1 = allocated();
                if (a0 >= 0 && a1 >= 0) sb.append(",\"").append(sides[s]).append("_host_bytes\":").append(Math.round((a1 - a0) * 1000.0 / n) / 1000.0);
                if (s == 1) {
                    reset.invoke(null);
                    long base = ((long[]) stats.invoke(null))[3];
                    pass(m, calls);
                    long[] st = (long[]) stats.invoke(null);
                    sb.append(",\"port_native_allocs\":").append(Math.round(st[1] * 1000.0 / n) / 1000.0);
                    sb.append(",\"port_native_peak\":").append(Math.max(0, st[4] - base));
                }
            }
            sb.append('}');
        }
        return sb.append("]}").toString();
    }
}

/** Access to the package-private string writer of ZaJson. */
final class ZaJsonAccess {
    static void str(StringBuilder sb, String s) {
        sb.append(ZaJson.enc(s));
    }
}
