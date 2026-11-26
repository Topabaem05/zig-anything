
// Typed calls (za_call_v): one thread's native buffer holds n ZaArg records
// (24 bytes: tag, pad, a, n), the result record, then UTF-16 text and number
// lists. Results are read where zart left them (valid until the next call
// on this thread). Safe Marshal calls only: no unsafe code needed.
internal static partial class __PORT__
{
    internal sealed class Za
    {
        [ThreadStatic] static Za local;
        const long Safe = 1L << 53;
        IntPtr p;
        int cap;
        int off;
        int n;
        int rc;

        ~Za() { if (p != IntPtr.Zero) Marshal.FreeHGlobal(p); }

        internal static Za Begin(int n, int data)
        {
            var z = local ??= new Za();
            int need = 24 * (n + 1) + data;
            if (need > z.cap)
            {
                if (z.p != IntPtr.Zero) Marshal.FreeHGlobal(z.p);
                z.cap = Math.Max(need, Math.Max(4096, 2 * z.cap));
                z.p = Marshal.AllocHGlobal(z.cap);
            }
            z.n = n;
            z.off = 24 * (n + 1);
            return z;
        }

        void Rec(IntPtr at, int tag, long a, long len)
        {
            Marshal.WriteInt32(at, 0, tag);
            Marshal.WriteInt32(at, 4, 0);
            Marshal.WriteInt64(at, 8, a);
            Marshal.WriteInt64(at, 16, len);
        }

        IntPtr Arg(int i) => p + 24 * i;
        internal void I64(int i, long v) => Rec(Arg(i), 2, v, 0);
        internal void U64(int i, ulong v) => Rec(Arg(i), 3, unchecked((long)v), 0);
        internal void F64(int i, double v) => Rec(Arg(i), 4, BitConverter.DoubleToInt64Bits(v), 0);
        internal void Bool(int i, bool v) => Rec(Arg(i), 1, v ? 1 : 0, 0);
        internal void Nul(int i) => Rec(Arg(i), 0, 0, 0);

        IntPtr Data(int bytes)
        {
            off = (off + 7) & ~7;
            var at = p + off;
            off += bytes;
            return at;
        }

        internal void Str(int i, string s)
        {
            if (s == null) { Nul(i); return; }
            var at = Data(2 * s.Length);
            for (int k = 0; k < s.Length; k++) Marshal.WriteInt16(at, 2 * k, (short)s[k]);
            Rec(Arg(i), 6, (long)at, s.Length);
        }

        internal void Longs(int i, long[] xs)
        {
            if (xs == null) { Nul(i); return; }
            var at = Data(8 * xs.Length);
            Marshal.Copy(xs, 0, at, xs.Length);
            Rec(Arg(i), 9, (long)at, xs.Length);
        }

        internal void Ints(int i, int[] xs)
        {
            if (xs == null) { Nul(i); return; }
            var at = Data(8 * xs.Length);
            for (int k = 0; k < xs.Length; k++) Marshal.WriteInt64(at, 8 * k, xs[k]);
            Rec(Arg(i), 9, (long)at, xs.Length);
        }

        internal void Doubles(int i, double[] xs)
        {
            if (xs == null) { Nul(i); return; }
            var at = Data(8 * xs.Length);
            Marshal.Copy(xs, 0, at, xs.Length);
            Rec(Arg(i), 8, (long)at, xs.Length);
        }

        /// 0 typed result, 1 error, 2 JSON result, 3 use the JSON path.
        internal int Call(int id)
        {
            rc = callV((uint)id, p, (uint)n, Arg(n));
            if (rc == -1) throw new OutOfMemoryException("zig-anything: the port ran out of memory");
            return rc;
        }

        static int TagAt(IntPtr r) => Marshal.ReadInt32(r, 0);
        static long AAt(IntPtr r) => Marshal.ReadInt64(r, 8);
        static long NAt(IntPtr r) => Marshal.ReadInt64(r, 16);
        IntPtr Out => Arg(n);
        internal int Tag => TagAt(Out);
        internal long A => AAt(Out);

        // Direct reads, exactly as the codec's Dec converts the JSON value;
        // false sends the result through Value() (same answer or exception).
        static bool IntAt(IntPtr r, long lo, long hi, out long v)
        {
            v = AAt(r);
            int t = TagAt(r);
            if (t == 3 && v < 0) return false;
            return (t == 2 || t == 3) && v >= lo && v <= hi;
        }

        internal bool Int(long lo, long hi, out long v) => IntAt(Out, lo, hi, out v);

        internal bool UInt(ulong hi, out ulong v)
        {
            long a = A;
            int t = Tag;
            v = unchecked((ulong)a);
            if (t == 2 && a < 0) return false;
            return (t == 2 || t == 3) && v <= hi;
        }

        static bool RealAt(IntPtr r, out double v)
        {
            long a = AAt(r);
            switch (TagAt(r))
            {
                case 4:
                    v = BitConverter.Int64BitsToDouble(a);
                    if (double.IsNaN(v)) v = double.NaN;
                    return true;
                case 2: v = a; return true;
                case 3: v = unchecked((ulong)a); return true;
            }
            v = 0;
            return false;
        }

        internal bool Real(out double v) => RealAt(Out, out v);

        static string TextAt(IntPtr r) => Marshal.PtrToStringUTF8((IntPtr)AAt(r), (int)NAt(r));
        internal string Text() => TextAt(Out);

        int ListLen() => rc == 0 && Tag == 7 ? (int)NAt(Out) : -1;
        IntPtr Item(int k) => (IntPtr)A + 24 * k;

        internal long[] LongsOut()
        {
            int len = ListLen();
            if (len < 0) return null;
            var a = new long[len];
            for (int k = 0; k < len; k++) if (!IntAt(Item(k), long.MinValue, long.MaxValue, out a[k])) return null;
            return a;
        }

        internal int[] IntsOut()
        {
            int len = ListLen();
            if (len < 0) return null;
            var a = new int[len];
            for (int k = 0; k < len; k++)
            {
                if (!IntAt(Item(k), int.MinValue, int.MaxValue, out var v)) return null;
                a[k] = (int)v;
            }
            return a;
        }

        internal double[] DoublesOut()
        {
            int len = ListLen();
            if (len < 0) return null;
            var a = new double[len];
            for (int k = 0; k < len; k++) if (!RealAt(Item(k), out a[k])) return null;
            return a;
        }

        internal string[] StrsOut()
        {
            int len = ListLen();
            if (len < 0) return null;
            var a = new string[len];
            for (int k = 0; k < len; k++)
            {
                var r = Item(k);
                if (TagAt(r) == 5) a[k] = TextAt(r);
                else if (TagAt(r) == 0) a[k] = null;
                else return null;
            }
            return a;
        }

        // The value the codec writes for a typed result (ulong, long, double,
        // string, lists, {"$tuple": [...]}), so Dec sees the JSON the port
        // would have written.
        static object Plain(IntPtr r, int depth)
        {
            long a = AAt(r);
            switch (TagAt(r))
            {
                case 0: return null;
                case 1: return a != 0;
                case 2: return a;
                case 3: return unchecked((ulong)a);
                case 4: return BitConverter.Int64BitsToDouble(a);
                case 5: return TextAt(r);
                case 7:
                case 10:
                    var l = new System.Collections.Generic.List<object>();
                    for (int k = 0; k < NAt(r) && depth < 64; k++) l.Add(Plain((IntPtr)a + 24 * k, depth + 1));
                    if (TagAt(r) == 7) return l;
                    return new System.Collections.Generic.Dictionary<string, object> { ["$tuple"] = l };
            }
            throw new InvalidOperationException("zig-anything: bad typed result");
        }

        /// The result as Call() returns it on the JSON path (or its exception).
        internal object Value(Type ret)
        {
            if (rc == 1)
            {
                var err = System.Text.Json.Nodes.JsonNode.Parse(Text());
                throw MakeException(err["type"].GetValue<string>(), err["message"]?.ToString() ?? "");
            }
            if (ret == typeof(void)) return null;
            var json = rc == 2 ? Text() : __CODEC__.Enc(Plain(Out, 0));
            return __CODEC__.Dec(System.Text.Json.Nodes.JsonNode.Parse(json), ret);
        }
    }
}
