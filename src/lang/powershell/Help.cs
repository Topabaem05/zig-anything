// PowerShell helpers for the zig-anything codec: plain .NET values from
// PowerShell objects (and back), for the driver and the wrapper.
public static class __HELP__
{
    // PSObject wrappers off, hashtables in their own order, collections as lists.
    public static object Unwrap(object v)
    {
        if (v is System.Management.Automation.PSObject p) v = p.BaseObject;
        if (v == null || v is string || v is byte[]) return v;
        if (v is System.Management.Automation.SwitchParameter sw) return sw.IsPresent;
        if (v is System.Collections.IDictionary d)
        {
            var o = new System.Collections.Specialized.OrderedDictionary();
            foreach (System.Collections.DictionaryEntry e in d) o[System.Convert.ToString(e.Key, System.Globalization.CultureInfo.InvariantCulture)] = Unwrap(e.Value);
            return o;
        }
        if (v is System.Collections.IEnumerable list)
        {
            var l = new System.Collections.Generic.List<object>();
            foreach (var x in list) l.Add(Unwrap(x));
            return l;
        }
        return v;
    }

    // A function's output: nothing is $null, one value is that value, more is a list.
    public static string Outcome(object[] output)
    {
        object v = output == null || output.Length == 0 ? null : output.Length == 1 ? output[0] : (object)output;
        return "{\"ok\":" + __CODEC__.Enc(Unwrap(v)) + "}";
    }

    static string Marker(System.Text.Json.Nodes.JsonObject o, string key) =>
        o.Count == 1 && o.ContainsKey(key) ? (o[key]?.ToJsonString() ?? "null") : null;

    // Any codec value as the natural PowerShell value: long or double,
    // string, bool, byte[], object[] and ordered hashtables.
    public static object DecAny(System.Text.Json.Nodes.JsonNode n)
    {
        var inv = System.Globalization.CultureInfo.InvariantCulture;
        if (n == null) return null;
        if (n is System.Text.Json.Nodes.JsonArray a)
        {
            var arr = new object[a.Count];
            for (int i = 0; i < a.Count; i++) arr[i] = DecAny(a[i]);
            return arr;
        }
        if (n is System.Text.Json.Nodes.JsonObject o)
        {
            if (Marker(o, "$nan") != null) return double.NaN;
            if (Marker(o, "$negzero") != null) return -0.0;
            if (Marker(o, "$inf") is string inf) return inf.StartsWith("-") ? double.NegativeInfinity : double.PositiveInfinity;
            if (Marker(o, "$bytes") is string b) return System.Convert.FromBase64String(System.Text.Json.JsonSerializer.Deserialize<string>(b));
            if (Marker(o, "$int") is string big)
            {
                var bi = System.Numerics.BigInteger.Parse(System.Text.Json.JsonSerializer.Deserialize<string>(big), inv);
                if (bi >= long.MinValue && bi <= long.MaxValue) return (long)bi;
                return bi;
            }
            var h = new System.Collections.Specialized.OrderedDictionary();
            foreach (var kv in o) h[kv.Key] = DecAny(kv.Value);
            return h;
        }
        var v = (System.Text.Json.Nodes.JsonValue)n;
        if (v.TryGetValue<bool>(out var flag)) return flag;
        if (v.TryGetValue<string>(out var s)) return s;
        var text = v.ToJsonString();
        if (text.IndexOfAny(new[] { '.', 'e', 'E' }) >= 0) return double.Parse(text, inv);
        var x = System.Numerics.BigInteger.Parse(text, inv);
        return x >= int.MinValue && x <= int.MaxValue ? (object)(int)x : x >= long.MinValue && x <= long.MaxValue ? (object)(long)x : x;
    }

    public static object[] DecArgs(string json)
    {
        var a = (System.Text.Json.Nodes.JsonArray)System.Text.Json.Nodes.JsonNode.Parse(json);
        var r = new object[a.Count];
        for (int i = 0; i < a.Count; i++) r[i] = DecAny(a[i]);
        return r;
    }

    public static string Enc(object v) => __CODEC__.Enc(Unwrap(v));
}
