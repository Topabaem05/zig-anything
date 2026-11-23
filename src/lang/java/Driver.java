// zig-anything Java driver. Generated; do not edit.
//
//   java Driver original <unit.json>   JSONL requests on stdin -> outcomes
//   java Driver port <unit.json>       same, through zigport.ZigPort
import java.io.BufferedReader;
import java.io.InputStreamReader;
import java.io.PrintStream;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;
import java.lang.reflect.Modifier;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.List;
import java.util.Map;
import zigport.ZaJson;

public class Driver {
    static String quote(String s) {
        StringBuilder sb = new StringBuilder();
        ZaJsonAccess.str(sb, s == null ? "" : s);
        return sb.toString();
    }

    public static void main(String[] args) throws Exception {
        String mode = args[0];
        @SuppressWarnings("unchecked")
        Map<String, Object> unit = (Map<String, Object>) ZaJson.parse(Files.readString(Path.of(args[1])));
        String className = mode.equals("port") ? "zigport.ZigPort" : (String) unit.get("module");
        PrintStream out = new PrintStream(new java.io.FileOutputStream(java.io.FileDescriptor.out), false, StandardCharsets.UTF_8);
        // Output of the unit must not reach the protocol stream.
        System.setOut(new PrintStream(java.io.OutputStream.nullOutputStream()));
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
        Class<?>[] types = m.getParameterTypes();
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

/** Access to the package-private string writer of ZaJson. */
final class ZaJsonAccess {
    static void str(StringBuilder sb, String s) {
        sb.append(ZaJson.enc(s));
    }
}
