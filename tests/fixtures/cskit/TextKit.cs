using System;
using System.Collections.Generic;

namespace Acme.Text
{
    public static class TextKit
    {
        public static long Clamp(long x, long lo, long hi)
        {
            if (lo > hi) throw new ArgumentException("lo > hi");
            return Math.Max(lo, Math.Min(x, hi));
        }

        public static double Mean(double[] xs)
        {
            if (xs.Length == 0) throw new DivideByZeroException("empty");
            double t = 0;
            foreach (var x in xs) t += x;
            return t / xs.Length;
        }

        public static int CountVowels(string s)
        {
            int n = 0;
            foreach (var c in s) if ("aeiouAEIOU".IndexOf(c) >= 0) n++;
            return n;
        }

        public static List<int> Range(int n)
        {
            if (n < 0 || n > 1000) throw new ArgumentOutOfRangeException(nameof(n), "out of range");
            var r = new List<int>();
            for (int i = 0; i < n; i++) r.Add(i * i);
            return r;
        }

        public static void Noop(int x) { }

        public static int Tally(ref int x) => x;
    }
}
