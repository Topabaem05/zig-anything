// zig-anything value codec for Java. Generated; do not edit.
package zigport;

import java.lang.reflect.Array;
import java.math.BigInteger;
import java.util.ArrayList;
import java.util.Base64;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/** JSON plus zig-anything markers ($nan, $inf, $negzero, $int, $bytes, $tuple, $str16). */
public final class ZaJson {
    private ZaJson() {}

    static final long SAFE = 1L << 53;

    // ---------------------------------------------------------------- encode

    public static String enc(Object v) {
        StringBuilder sb = new StringBuilder();
        enc(sb, v);
        return sb.toString();
    }

    static void enc(StringBuilder sb, Object v) {
        if (v == null) { sb.append("null"); return; }
        if (v instanceof Boolean b) { sb.append(b ? "true" : "false"); return; }
        if (v instanceof Byte || v instanceof Short || v instanceof Integer || v instanceof Long) {
            long x = ((Number) v).longValue();
            if (x > SAFE || x < -SAFE) sb.append("{\"$int\":\"").append(x).append("\"}");
            else sb.append(x);
            return;
        }
        if (v instanceof BigInteger bi) { sb.append("{\"$int\":\"").append(bi).append("\"}"); return; }
        if (v instanceof Float || v instanceof Double) {
            double d = ((Number) v).doubleValue();
            if (Double.isNaN(d)) sb.append("{\"$nan\":1}");
            else if (Double.isInfinite(d)) sb.append(d > 0 ? "{\"$inf\":1}" : "{\"$inf\":-1}");
            else if (d == 0 && 1 / d < 0) sb.append("{\"$negzero\":1}");
            else sb.append(Double.toString(d));
            return;
        }
        if (v instanceof Character c) { str(sb, String.valueOf(c)); return; }
        if (v instanceof String s) { str(sb, s); return; }
        if (v instanceof byte[] bs) { sb.append("{\"$bytes\":\"").append(Base64.getEncoder().encodeToString(bs)).append("\"}"); return; }
        if (v.getClass().isArray()) {
            sb.append('[');
            for (int i = 0; i < Array.getLength(v); i++) { if (i > 0) sb.append(','); enc(sb, Array.get(v, i)); }
            sb.append(']');
            return;
        }
        if (v instanceof List<?> l) {
            sb.append('[');
            for (int i = 0; i < l.size(); i++) { if (i > 0) sb.append(','); enc(sb, l.get(i)); }
            sb.append(']');
            return;
        }
        if (v instanceof Map<?, ?> m) {
            sb.append('{');
            boolean first = true;
            for (Map.Entry<?, ?> e : m.entrySet()) {
                if (!first) sb.append(',');
                first = false;
                str(sb, String.valueOf(e.getKey()));
                sb.append(':');
                enc(sb, e.getValue());
            }
            sb.append('}');
            return;
        }
        sb.append("{\"$repr\":");
        str(sb, String.valueOf(v));
        sb.append('}');
    }

    static void str(StringBuilder sb, String s) {
        for (int i = 0; i < s.length(); i++) {
            char c = s.charAt(i);
            boolean lone = Character.isHighSurrogate(c) ? (i + 1 >= s.length() || !Character.isLowSurrogate(s.charAt(i + 1)))
                    : Character.isLowSurrogate(c) && (i == 0 || !Character.isHighSurrogate(s.charAt(i - 1)));
            if (lone) {
                sb.append("{\"$str16\":[");
                for (int k = 0; k < s.length(); k++) { if (k > 0) sb.append(','); sb.append((int) s.charAt(k)); }
                sb.append("]}");
                return;
            }
        }
        sb.append('"');
        for (int i = 0; i < s.length(); i++) {
            char c = s.charAt(i);
            switch (c) {
                case '"' -> sb.append("\\\"");
                case '\\' -> sb.append("\\\\");
                case '\n' -> sb.append("\\n");
                case '\r' -> sb.append("\\r");
                case '\t' -> sb.append("\\t");
                default -> { if (c < 0x20) sb.append(String.format("\\u%04x", (int) c)); else sb.append(c); }
            }
        }
        sb.append('"');
    }

    // ---------------------------------------------------------------- parse

    public static Object parse(String s) {
        int[] pos = {0};
        Object v = value(s, pos);
        return v;
    }

    static void ws(String s, int[] p) { while (p[0] < s.length() && " \t\r\n".indexOf(s.charAt(p[0])) >= 0) p[0]++; }

    static Object value(String s, int[] p) {
        ws(s, p);
        char c = s.charAt(p[0]);
        if (c == '{') {
            p[0]++;
            Map<String, Object> m = new LinkedHashMap<>();
            ws(s, p);
            if (s.charAt(p[0]) == '}') { p[0]++; return m; }
            while (true) {
                ws(s, p);
                String k = (String) value(s, p);
                ws(s, p);
                p[0]++; // ':'
                m.put(k, value(s, p));
                ws(s, p);
                if (s.charAt(p[0]++) == '}') return m;
            }
        }
        if (c == '[') {
            p[0]++;
            List<Object> l = new ArrayList<>();
            ws(s, p);
            if (s.charAt(p[0]) == ']') { p[0]++; return l; }
            while (true) {
                l.add(value(s, p));
                ws(s, p);
                if (s.charAt(p[0]++) == ']') return l;
            }
        }
        if (c == '"') {
            StringBuilder sb = new StringBuilder();
            p[0]++;
            while (true) {
                char ch = s.charAt(p[0]++);
                if (ch == '"') return sb.toString();
                if (ch != '\\') { sb.append(ch); continue; }
                char e = s.charAt(p[0]++);
                switch (e) {
                    case 'n' -> sb.append('\n');
                    case 't' -> sb.append('\t');
                    case 'r' -> sb.append('\r');
                    case 'b' -> sb.append('\b');
                    case 'f' -> sb.append('\f');
                    case 'u' -> { sb.append((char) Integer.parseInt(s.substring(p[0], p[0] + 4), 16)); p[0] += 4; }
                    default -> sb.append(e);
                }
            }
        }
        if (s.startsWith("true", p[0])) { p[0] += 4; return Boolean.TRUE; }
        if (s.startsWith("false", p[0])) { p[0] += 5; return Boolean.FALSE; }
        if (s.startsWith("null", p[0])) { p[0] += 4; return null; }
        int start = p[0];
        while (p[0] < s.length() && "+-0123456789.eE".indexOf(s.charAt(p[0])) >= 0) p[0]++;
        String num = s.substring(start, p[0]);
        if (num.contains(".") || num.contains("e") || num.contains("E")) return Double.parseDouble(num);
        BigInteger bi = new BigInteger(num);
        return bi.bitLength() < 64 ? (Object) bi.longValue() : bi;
    }

    // ---------------------------------------------------------------- decode

    public static final class TypeMismatch extends RuntimeException {
        public TypeMismatch(String m) { super(m); }
    }

    static Object marker(Object v, String key) {
        if (v instanceof Map<?, ?> m && m.size() == 1 && m.containsKey(key)) return m.get(key);
        return null;
    }

    static BigInteger integer(Object v) {
        if (v instanceof Long l) return BigInteger.valueOf(l);
        if (v instanceof BigInteger b) return b;
        Object s = marker(v, "$int");
        if (s instanceof String str) return new BigInteger(str);
        throw new TypeMismatch("expected an integer");
    }

    static double real(Object v) {
        if (v instanceof Double d) return d;
        if (v instanceof Long l) return l;
        if (marker(v, "$nan") != null) return Double.NaN;
        if (marker(v, "$negzero") != null) return -0.0;
        Object inf = marker(v, "$inf");
        if (inf instanceof Long l) return l < 0 ? Double.NEGATIVE_INFINITY : Double.POSITIVE_INFINITY;
        throw new TypeMismatch("expected a number");
    }

    static long ranged(Object v, long lo, long hi) {
        BigInteger b = integer(v);
        if (b.compareTo(BigInteger.valueOf(lo)) < 0 || b.compareTo(BigInteger.valueOf(hi)) > 0) throw new TypeMismatch("integer out of range");
        return b.longValue();
    }

    /** Converts a parsed codec value to Java type t. */
    /** Captures a generic type: {@code new TypeRef<List<Integer>>() {}.type}. */
    public abstract static class TypeRef<T> {
        public final java.lang.reflect.Type type =
            ((java.lang.reflect.ParameterizedType) getClass().getGenericSuperclass()).getActualTypeArguments()[0];
    }

    /** Decodes into a possibly generic type: List<T>, Map<String, T>, or a class. */
    public static Object decode(Object v, java.lang.reflect.Type t) {
        if (t instanceof Class<?> c) return decode(v, c);
        if (t instanceof java.lang.reflect.ParameterizedType pt && pt.getRawType() instanceof Class<?> raw) {
            if (v == null) return null;
            java.lang.reflect.Type[] a = pt.getActualTypeArguments();
            if (java.util.Collection.class.isAssignableFrom(raw)) {
                Object items = v;
                Object tup = marker(v, "$tuple");
                if (tup != null) items = tup;
                if (!(items instanceof List<?> l)) throw new TypeMismatch("expected a list");
                java.util.ArrayList<Object> out = new java.util.ArrayList<>(l.size());
                for (Object o : l) out.add(decode(o, a[0]));
                return out;
            }
            if (Map.class.isAssignableFrom(raw)) {
                if (!(v instanceof Map<?, ?> m)) throw new TypeMismatch("expected a map");
                if (m.size() == 1 && m.keySet().iterator().next() instanceof String k && k.startsWith("$")) throw new TypeMismatch("expected a map");
                java.util.LinkedHashMap<String, Object> out = new java.util.LinkedHashMap<>();
                for (Map.Entry<?, ?> e : m.entrySet()) out.put((String) e.getKey(), decode(e.getValue(), a[1]));
                return out;
            }
        }
        throw new TypeMismatch("unsupported type " + t.getTypeName());
    }

    public static Object decode(Object v, Class<?> t) {
        // Boxed types, strings and arrays may be null.
        if (v == null && !t.isPrimitive()) return null;
        if (t == int.class || t == Integer.class) return (int) ranged(v, Integer.MIN_VALUE, Integer.MAX_VALUE);
        if (t == long.class || t == Long.class) return ranged(v, Long.MIN_VALUE, Long.MAX_VALUE);
        if (t == short.class || t == Short.class) return (short) ranged(v, Short.MIN_VALUE, Short.MAX_VALUE);
        if (t == byte.class || t == Byte.class) return (byte) ranged(v, Byte.MIN_VALUE, Byte.MAX_VALUE);
        if (t == double.class || t == Double.class) return real(v);
        if (t == float.class || t == Float.class) return (float) real(v);
        if (t == boolean.class || t == Boolean.class) {
            if (v instanceof Boolean b) return b;
            throw new TypeMismatch("expected a boolean");
        }
        if (t == String.class) {
            if (v instanceof String s) return s;
            Object u = marker(v, "$str16");
            if (u instanceof List<?> l) {
                StringBuilder sb = new StringBuilder();
                for (Object o : l) sb.append((char) ((Long) o).intValue());
                return sb.toString();
            }
            if (v == null) return null;
            throw new TypeMismatch("expected a string");
        }
        if (t == byte[].class) {
            Object b = marker(v, "$bytes");
            if (b instanceof String s) return Base64.getDecoder().decode(s);
            throw new TypeMismatch("expected bytes");
        }
        if (t.isArray()) {
            Object items = v;
            Object tup = marker(v, "$tuple");
            if (tup != null) items = tup;
            if (items == null) return null;
            if (!(items instanceof List<?> l)) throw new TypeMismatch("expected a list");
            Object arr = Array.newInstance(t.getComponentType(), l.size());
            for (int i = 0; i < l.size(); i++) Array.set(arr, i, decode(l.get(i), t.getComponentType()));
            return arr;
        }
        if (t == Object.class) return v;
        throw new TypeMismatch("unsupported type " + t.getName());
    }

    /** Builds the exception named by a port error, or a ZigPortException. */
    public static RuntimeException error(String type, String message) {
        for (String prefix : new String[] {"java.lang.", "java.util.", "java.io.", ""}) {
            try {
                Class<?> c = Class.forName(prefix + type);
                if (RuntimeException.class.isAssignableFrom(c)) {
                    return (RuntimeException) c.getConstructor(String.class).newInstance(message.isEmpty() ? null : message);
                }
            } catch (ReflectiveOperationException | LinkageError ignored) {
                // try the next package
            }
        }
        return new ZigPortException(type, message);
    }

    public static final class ZigPortException extends RuntimeException {
        public final String type;
        public ZigPortException(String type, String message) { super(message); this.type = type; }
    }
}
