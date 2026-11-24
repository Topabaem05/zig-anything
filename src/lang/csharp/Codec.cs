// zig-anything value codec for C# (JSON plus marker objects), shared by the
// driver and every generated wrapper (the class name is per unit).
//   {"$nan":1} {"$inf":1|-1} {"$negzero":1} {"$int":"123..."} {"$bytes":"<base64>"}
// Integers and floats are different values: floats always carry a "." or
// an exponent.
public static class __CODEC__
{
    const double Safe = 9007199254740992.0; // 2^53

    static bool IsInt(System.Type t) =>
        t == typeof(sbyte) || t == typeof(short) || t == typeof(int) || t == typeof(long) ||
        t == typeof(byte) || t == typeof(ushort) || t == typeof(uint) || t == typeof(ulong);

    public static string Enc(object v)
    {
        var sb = new System.Text.StringBuilder();
        Write(sb, v);
        return sb.ToString();
    }

    public static void Write(System.Text.StringBuilder sb, object v)
    {
        var inv = System.Globalization.CultureInfo.InvariantCulture;
        switch (v)
        {
            case null: sb.Append("null"); return;
            case bool b: sb.Append(b ? "true" : "false"); return;
            case string s: WriteString(sb, s); return;
            case byte[] bytes: sb.Append("{\"$bytes\":\"").Append(System.Convert.ToBase64String(bytes)).Append("\"}"); return;
            case double d: WriteFloat(sb, d); return;
            case float f: WriteFloat(sb, f); return;
            case ulong u:
                if (u > 9007199254740992UL) sb.Append("{\"$int\":\"").Append(u.ToString(inv)).Append("\"}");
                else sb.Append(u.ToString(inv));
                return;
            case System.Numerics.BigInteger bi:
                if (System.Numerics.BigInteger.Abs(bi) > new System.Numerics.BigInteger(9007199254740992L)) sb.Append("{\"$int\":\"").Append(bi.ToString(inv)).Append("\"}");
                else sb.Append(bi.ToString(inv));
                return;
        }
        if (IsInt(v.GetType()))
        {
            long x = System.Convert.ToInt64(v, inv);
            if (x > 9007199254740992L || x < -9007199254740992L) sb.Append("{\"$int\":\"").Append(x.ToString(inv)).Append("\"}");
            else sb.Append(x.ToString(inv));
            return;
        }
        if (v is System.Collections.IDictionary dict)
        {
            sb.Append('{');
            bool first = true;
            foreach (System.Collections.DictionaryEntry e in dict)
            {
                if (!first) sb.Append(',');
                first = false;
                WriteString(sb, System.Convert.ToString(e.Key, inv));
                sb.Append(':');
                Write(sb, e.Value);
            }
            sb.Append('}');
            return;
        }
        if (v is System.Collections.IEnumerable list)
        {
            sb.Append('[');
            bool first = true;
            foreach (var x in list)
            {
                if (!first) sb.Append(',');
                first = false;
                Write(sb, x);
            }
            sb.Append(']');
            return;
        }
        // Records and plain classes: their public properties, as an object.
        sb.Append('{');
        bool f1 = true;
        foreach (var p in v.GetType().GetProperties(System.Reflection.BindingFlags.Public | System.Reflection.BindingFlags.Instance))
        {
            if (p.GetIndexParameters().Length > 0) continue;
            if (!f1) sb.Append(',');
            f1 = false;
            WriteString(sb, p.Name);
            sb.Append(':');
            Write(sb, p.GetValue(v));
        }
        sb.Append('}');
    }

    static void WriteFloat(System.Text.StringBuilder sb, double d)
    {
        if (double.IsNaN(d)) { sb.Append("{\"$nan\":1}"); return; }
        if (double.IsInfinity(d)) { sb.Append(d > 0 ? "{\"$inf\":1}" : "{\"$inf\":-1}"); return; }
        if (d == 0 && double.IsNegative(d)) { sb.Append("{\"$negzero\":1}"); return; }
        var s = d.ToString("R", System.Globalization.CultureInfo.InvariantCulture);
        sb.Append(s);
        if (s.IndexOfAny(new[] { '.', 'E', 'e' }) < 0) sb.Append(".0");
    }

    static void WriteString(System.Text.StringBuilder sb, string s)
    {
        sb.Append('"');
        foreach (char c in s)
        {
            switch (c)
            {
                case '"': sb.Append("\\\""); break;
                case '\\': sb.Append("\\\\"); break;
                case '\n': sb.Append("\\n"); break;
                case '\r': sb.Append("\\r"); break;
                case '\t': sb.Append("\\t"); break;
                case '\b': sb.Append("\\b"); break;
                case '\f': sb.Append("\\f"); break;
                default:
                    if (c < 0x20) sb.Append("\\u").Append(((int)c).ToString("x4"));
                    else sb.Append(c);
                    break;
            }
        }
        sb.Append('"');
    }

    static string Marker(System.Text.Json.Nodes.JsonNode n, string key)
    {
        if (n is System.Text.Json.Nodes.JsonObject o && o.Count == 1 && o.ContainsKey(key)) return o[key]?.ToJsonString() ?? "null";
        return null;
    }

    public static object Dec(System.Text.Json.Nodes.JsonNode n, System.Type t)
    {
        var inv = System.Globalization.CultureInfo.InvariantCulture;
        var under = System.Nullable.GetUnderlyingType(t);
        if (under != null) return n == null ? null : Dec(n, under);
        if (n == null) return t.IsValueType ? throw new System.ArgumentException("null for " + t.Name) : null;
        if (t == typeof(object)) return System.Text.Json.JsonSerializer.Deserialize<object>(n.ToJsonString());
        if (t == typeof(string)) return n.GetValue<string>();
        if (t == typeof(bool)) return n.GetValue<bool>();
        if (t == typeof(byte[]))
        {
            var b = Marker(n, "$bytes") ?? throw new System.ArgumentException("expected bytes");
            return System.Convert.FromBase64String(System.Text.Json.JsonSerializer.Deserialize<string>(b));
        }
        if (t == typeof(double) || t == typeof(float))
        {
            double d;
            if (Marker(n, "$nan") != null) d = double.NaN;
            else if (Marker(n, "$negzero") != null) d = -0.0;
            else if (Marker(n, "$inf") is string inf) d = inf.StartsWith("-") ? double.NegativeInfinity : double.PositiveInfinity;
            else if (Marker(n, "$int") is string big) d = double.Parse(System.Text.Json.JsonSerializer.Deserialize<string>(big), inv);
            else d = n.GetValue<double>();
            return t == typeof(float) ? (object)(float)d : d;
        }
        if (IsInt(t))
        {
            string text = Marker(n, "$int") is string big ? System.Text.Json.JsonSerializer.Deserialize<string>(big) : n.ToJsonString();
            if (text.Contains('.') || text.Contains('e') || text.Contains('E')) throw new System.ArgumentException("expected an integer");
            var bi = System.Numerics.BigInteger.Parse(text, inv);
            // Explicit conversions throw OverflowException out of range.
            if (t == typeof(long)) return (long)bi;
            if (t == typeof(int)) return (int)bi;
            if (t == typeof(short)) return (short)bi;
            if (t == typeof(sbyte)) return (sbyte)bi;
            if (t == typeof(ulong)) return (ulong)bi;
            if (t == typeof(uint)) return (uint)bi;
            if (t == typeof(ushort)) return (ushort)bi;
            return (byte)bi;
        }
        if (t.IsArray)
        {
            var arr = (System.Text.Json.Nodes.JsonArray)n;
            var et = t.GetElementType();
            var a = System.Array.CreateInstance(et, arr.Count);
            for (int i = 0; i < arr.Count; i++) a.SetValue(Dec(arr[i], et), i);
            return a;
        }
        if (t.IsGenericType)
        {
            var g = t.GetGenericTypeDefinition();
            var ga = t.GetGenericArguments();
            if (g == typeof(System.Collections.Generic.List<>) || g == typeof(System.Collections.Generic.IList<>) || g == typeof(System.Collections.Generic.IReadOnlyList<>) || g == typeof(System.Collections.Generic.IEnumerable<>))
            {
                var lt = typeof(System.Collections.Generic.List<>).MakeGenericType(ga[0]);
                var list = (System.Collections.IList)System.Activator.CreateInstance(lt);
                foreach (var x in (System.Text.Json.Nodes.JsonArray)n) list.Add(Dec(x, ga[0]));
                return list;
            }
            if ((g == typeof(System.Collections.Generic.Dictionary<,>) || g == typeof(System.Collections.Generic.IDictionary<,>) || g == typeof(System.Collections.Generic.IReadOnlyDictionary<,>)) && ga[0] == typeof(string))
            {
                var dt = typeof(System.Collections.Generic.Dictionary<,>).MakeGenericType(ga);
                var dict = (System.Collections.IDictionary)System.Activator.CreateInstance(dt);
                foreach (var kv in (System.Text.Json.Nodes.JsonObject)n) dict[kv.Key] = Dec(kv.Value, ga[1]);
                return dict;
            }
        }
        // Records and plain classes: a constructor with the properties' names,
        // else settable properties.
        var obj = (System.Text.Json.Nodes.JsonObject)n;
        foreach (var c in t.GetConstructors())
        {
            var ps = c.GetParameters();
            if (ps.Length == 0) continue;
            var vals = new object[ps.Length];
            bool ok = true;
            for (int i = 0; i < ps.Length; i++)
            {
                var key = System.Linq.Enumerable.FirstOrDefault(obj, kv => string.Equals(kv.Key, ps[i].Name, System.StringComparison.OrdinalIgnoreCase)).Key;
                if (key == null) { ok = false; break; }
                vals[i] = Dec(obj[key], ps[i].ParameterType);
            }
            if (ok) return c.Invoke(vals);
        }
        var inst = System.Activator.CreateInstance(t);
        foreach (var kv in obj)
        {
            var p = t.GetProperty(kv.Key);
            if (p != null && p.CanWrite) p.SetValue(inst, Dec(kv.Value, p.PropertyType));
        }
        return inst;
    }
}
