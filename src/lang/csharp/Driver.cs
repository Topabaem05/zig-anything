// zig-anything C# driver, compiled with the original's sources (and, for
// port mode, the generated wrapper) into one console program.
//
//   za_driver analyze <file.cs>         print analyze@1 JSON for the file's public static methods
//   za_driver original <unit.json>      JSONL requests on stdin -> outcomes
//   za_driver port <unit.json>          same, through the generated wrapper (<namespace>.Zig)
//   za_driver bench <unit.json> <cases.jsonl> <ms>
using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Text;
using System.Text.Json.Nodes;

namespace ZigAnythingDriver
{
    internal static class Program
    {
        static readonly BindingFlags Statics = BindingFlags.Public | BindingFlags.Static | BindingFlags.DeclaredOnly;

        static bool IsDriverOrWrapper(Type t) =>
            t.Namespace == "ZigAnythingDriver" || (t.Namespace ?? "").EndsWith(".Zig") || t.Namespace == "Zig" || t.Name.StartsWith("ZaCodec") || t.Name.StartsWith("ZaPort");

        // C# type -> the generator's type dialect, or null when not portable.
        static string Dialect(Type t)
        {
            var u = Nullable.GetUnderlyingType(t);
            if (u != null) { var d = Dialect(u); return d == null ? null : d + "?"; }
            if (t == typeof(int)) return "i32";
            if (t == typeof(long)) return "i64";
            if (t == typeof(short)) return "i16";
            if (t == typeof(sbyte)) return "i8";
            if (t == typeof(byte)) return "u8";
            if (t == typeof(ushort)) return "u16";
            if (t == typeof(uint)) return "u32";
            if (t == typeof(double)) return "float";
            if (t == typeof(float)) return "f32";
            if (t == typeof(bool)) return "bool";
            if (t == typeof(string)) return "str";
            if (t == typeof(byte[])) return "bytes";
            if (t == typeof(void)) return "None";
            if (t.IsArray) { var e = Dialect(t.GetElementType()); return e == null ? null : "list[" + e.TrimEnd('?') + "]"; }
            if (t.IsGenericType)
            {
                var g = t.GetGenericTypeDefinition();
                var a = t.GetGenericArguments();
                if (g == typeof(List<>) || g == typeof(IList<>) || g == typeof(IReadOnlyList<>) || g == typeof(IEnumerable<>))
                {
                    var e = Dialect(a[0]);
                    return e == null ? null : "list[" + e.TrimEnd('?') + "]";
                }
                if ((g == typeof(Dictionary<,>) || g == typeof(IDictionary<,>) || g == typeof(IReadOnlyDictionary<,>)) && a[0] == typeof(string))
                {
                    var v = Dialect(a[1]);
                    return v == null ? null : "dict[str, " + v.TrimEnd('?') + "]";
                }
            }
            return null;
        }

        // C# source spelling of a type, for the wrapper's signatures.
        static string Spell(Type t)
        {
            var u = Nullable.GetUnderlyingType(t);
            if (u != null) return Spell(u) + "?";
            var names = new Dictionary<Type, string> {
                [typeof(int)] = "int", [typeof(long)] = "long", [typeof(short)] = "short", [typeof(sbyte)] = "sbyte",
                [typeof(byte)] = "byte", [typeof(ushort)] = "ushort", [typeof(uint)] = "uint", [typeof(ulong)] = "ulong",
                [typeof(double)] = "double", [typeof(float)] = "float", [typeof(bool)] = "bool", [typeof(string)] = "string",
                [typeof(void)] = "void", [typeof(object)] = "object",
            };
            if (names.TryGetValue(t, out var n)) return n;
            if (t.IsArray) return Spell(t.GetElementType()) + "[]";
            if (t.IsGenericType)
            {
                var raw = t.GetGenericTypeDefinition().FullName;
                raw = raw.Substring(0, raw.IndexOf('`'));
                return "global::" + raw + "<" + string.Join(", ", t.GetGenericArguments().Select(Spell)) + ">";
            }
            return "global::" + t.FullName.Replace('+', '.');
        }

        static string J(string s) => ZaDriverCodec.Enc(s);

        static int Analyze(string path)
        {
            var src = File.ReadAllText(path);
            var lines = src.Split('\n');
            var methods = new List<(Type, MethodInfo)>();
            foreach (var t in Assembly.GetExecutingAssembly().GetTypes())
            {
                if (IsDriverOrWrapper(t) || !t.IsPublic || t.IsNested) continue;
                foreach (var m in t.GetMethods(Statics))
                    if (!m.IsSpecialName && !m.IsGenericMethodDefinition) methods.Add((t, m));
            }
            var counts = methods.GroupBy(x => x.Item2.Name).ToDictionary(g => g.Key, g => g.Count());
            var fns = new List<string>();
            var risks = new List<string>();
            string module = null;
            foreach (var (t, m) in methods)
            {
                module ??= t.Namespace;
                int line = 1;
                for (int i = 0; i < lines.Length; i++)
                    if (lines[i].Contains("static") && System.Text.RegularExpressions.Regex.IsMatch(lines[i], "\\b" + m.Name + "\\s*[(<]")) { line = i + 1; break; }
                var ps = m.GetParameters();
                string why = null;
                if (ps.Any(p => p.ParameterType.IsByRef || p.IsOut)) why = "ref or out parameters";
                else if (ps.Any(p => p.GetCustomAttribute<ParamArrayAttribute>() != null)) why = "params arrays";
                else if (ps.Any(p => p.HasDefaultValue)) why = "default values";
                else if (ps.Any(p => Dialect(p.ParameterType) == null)) why = "a parameter type the bridge does not carry (" + string.Join(", ", ps.Where(p => Dialect(p.ParameterType) == null).Select(p => Spell(p.ParameterType))) + ")";
                else if (m.ReturnType != typeof(void) && Dialect(m.ReturnType) == null) why = "its return type (" + Spell(m.ReturnType) + ")";
                if (why != null)
                {
                    risks.Add("{\"line\":" + line + ",\"kind\":\"signature\",\"detail\":" + J(t.Name + "." + m.Name + " has " + why + "; kept in C#") + "}");
                    continue;
                }
                var name = counts[m.Name] > 1 ? t.Name + "_" + m.Name : m.Name;
                var pj = string.Join(",", ps.Select(p => "{\"name\":" + J(p.Name) + ",\"type\":" + J(Dialect(p.ParameterType)) + ",\"ctype\":" + J(Spell(p.ParameterType)) + "}"));
                fns.Add("{\"name\":" + J(name) + ",\"params\":[" + pj + "],\"returns\":" + J(Dialect(m.ReturnType)) + ",\"creturns\":" + J(Spell(m.ReturnType)) +
                        ",\"owner\":" + J(t.FullName) + ",\"method\":" + J(m.Name) + ",\"line\":" + line + "}");
            }
            foreach (System.Text.RegularExpressions.Match x in System.Text.RegularExpressions.Regex.Matches(src, "\\b(DateTime\\.Now|DateTime\\.UtcNow|new Random|Guid\\.NewGuid|Environment\\.TickCount)\\b"))
                risks.Add("{\"line\":" + (src.Substring(0, x.Index).Count(c => c == '\n') + 1) + ",\"kind\":\"nondeterministic\",\"detail\":" + J("uses " + x.Value) + "}");
            Console.Out.Write("{\"schema\":\"zig-anything/analyze@1\",\"lang\":\"csharp\",\"source\":" + J(path) + ",\"module\":" + (module == null ? "null" : J(module)) +
                              ",\"functions\":[" + string.Join(",", fns) + "],\"risks\":[" + string.Join(",", risks) + "]}\n");
            return 0;
        }

        // Unit function name -> method: the original's, or the wrapper's in <namespace>.Zig.
        static Dictionary<string, MethodInfo> Methods(JsonNode unit, bool port)
        {
            var map = new Dictionary<string, MethodInfo>();
            var asm = Assembly.GetExecutingAssembly();
            foreach (var f in unit["functions"].AsArray())
            {
                var owner = f["owner"].GetValue<string>();
                if (port)
                {
                    var dot = owner.LastIndexOf('.');
                    owner = dot < 0 ? "Zig." + owner : owner.Substring(0, dot) + ".Zig." + owner.Substring(dot + 1);
                }
                var t = asm.GetType(owner);
                var types = f["params"].AsArray().Select(p => p["ctype"].GetValue<string>()).ToArray();
                var m = t?.GetMethods(Statics).FirstOrDefault(x => x.Name == f["method"].GetValue<string>() && x.GetParameters().Length == types.Length);
                if (m != null) map[f["name"].GetValue<string>()] = m;
            }
            return map;
        }

        static string Call(MethodInfo m, JsonArray args)
        {
            object[] vals;
            var ps = m.GetParameters();
            try
            {
                if (args.Count != ps.Length) throw new ArgumentException("expected " + ps.Length + " arguments, got " + args.Count);
                vals = new object[ps.Length];
                for (int i = 0; i < ps.Length; i++) vals[i] = ZaDriverCodec.Dec(args[i], ps[i].ParameterType);
            }
            catch (Exception e)
            {
                return "{\"err\":{\"type\":\"TypeError\",\"message\":" + J(e.Message) + "}}";
            }
            try
            {
                var r = m.Invoke(null, vals);
                return "{\"ok\":" + (m.ReturnType == typeof(void) ? "null" : ZaDriverCodec.Enc(r)) + "}";
            }
            catch (TargetInvocationException te) when (te.InnerException != null)
            {
                var e = te.InnerException;
                return "{\"err\":{\"type\":" + J(e.GetType().Name) + ",\"message\":" + J(e.Message) + "}}";
            }
        }

        static int Serve(JsonNode unit, bool port)
        {
            var methods = Methods(unit, port);
            var stdin = new StreamReader(Console.OpenStandardInput(), new UTF8Encoding(false));
            var stdout = new StreamWriter(Console.OpenStandardOutput(), new UTF8Encoding(false));
            // Printing inside the unit must not corrupt the protocol stream.
            Console.SetOut(TextWriter.Null);
            string line;
            while ((line = stdin.ReadLine()) != null)
            {
                if (line.Trim().Length == 0) continue;
                var req = JsonNode.Parse(line);
                var name = req["fn"].GetValue<string>();
                stdout.Write(methods.TryGetValue(name, out var m)
                    ? Call(m, req["args"].AsArray())
                    : "{\"err\":{\"type\":\"ZartUnknownFunction\",\"message\":" + J(name) + "}}");
                stdout.Write('\n');
            }
            stdout.Flush();
            return 0;
        }

        static int Bench(JsonNode unit, string casesPath, int minMs)
        {
            var orig = Methods(unit, false);
            var port = Methods(unit, true);
            var cases = new Dictionary<string, List<object[]>>();
            foreach (var l in File.ReadLines(casesPath))
            {
                if (l.Trim().Length == 0) continue;
                var c = JsonNode.Parse(l);
                if (c["flaky"]?.GetValue<bool>() == true) continue;
                var name = c["fn"].GetValue<string>();
                if (!orig.TryGetValue(name, out var m)) continue;
                var ps = m.GetParameters();
                var args = c["args"].AsArray();
                try
                {
                    var vals = new object[ps.Length];
                    for (int i = 0; i < ps.Length; i++) vals[i] = ZaDriverCodec.Dec(args[i], ps[i].ParameterType);
                    if (!cases.ContainsKey(name)) cases[name] = new List<object[]>();
                    cases[name].Add(vals);
                }
                catch (Exception) { }
            }
            var rows = new List<string>();
            foreach (var kv in cases.OrderBy(k => k.Key))
            {
                long Time(MethodInfo m)
                {
                    var sw = System.Diagnostics.Stopwatch.StartNew();
                    long rounds = 0;
                    do
                    {
                        foreach (var a in kv.Value) { try { m.Invoke(null, a); } catch (Exception) { } }
                        rounds++;
                    } while (sw.ElapsedMilliseconds < minMs);
                    return (long)(sw.Elapsed.TotalMilliseconds * 1e6 / (rounds * Math.Max(1, kv.Value.Count)));
                }
                rows.Add("{\"fn\":" + J(kv.Key) + ",\"calls\":" + kv.Value.Count + ",\"original_ns\":" + Time(orig[kv.Key]) + ",\"port_ns\":" + Time(port[kv.Key]) + "}");
            }
            Console.Out.Write("{\"schema\":\"zig-anything/bench@1\",\"functions\":[" + string.Join(",", rows) + "]}\n");
            return 0;
        }

        static int Main(string[] argv)
        {
            System.Globalization.CultureInfo.DefaultThreadCurrentCulture = System.Globalization.CultureInfo.InvariantCulture;
            System.Threading.Thread.CurrentThread.CurrentCulture = System.Globalization.CultureInfo.InvariantCulture;
            switch (argv[0])
            {
                case "analyze": return Analyze(argv[1]);
                case "original": return Serve(JsonNode.Parse(File.ReadAllText(argv[1])), false);
                case "port": return Serve(JsonNode.Parse(File.ReadAllText(argv[1])), true);
                case "bench": return Bench(JsonNode.Parse(File.ReadAllText(argv[1])), argv[2], int.Parse(argv[3]));
                default: Console.Error.WriteLine("unknown mode " + argv[0]); return 2;
            }
        }
    }
}
