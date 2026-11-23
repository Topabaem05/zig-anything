package demo.text;

/** TextOps: small static methods used as an "original" in zig-anything tests. */
public class TextOps {
    /** Math.floorMod; throws ArithmeticException when b == 0. */
    public static int floorMod(int a, int b) {
        return Math.floorMod(a, b);
    }

    /** Running sums with int overflow (wraps). */
    public static int[] cumsum(int[] xs) {
        int[] out = new int[xs.length];
        int s = 0;
        for (int i = 0; i < xs.length; i++) {
            s += xs[i];
            out[i] = s;
        }
        return out;
    }

    /** Palindrome over UTF-16 code units. */
    public static boolean isPalindrome(String s) {
        for (int i = 0, j = s.length() - 1; i < j; i++, j--) {
            if (s.charAt(i) != s.charAt(j)) return false;
        }
        return true;
    }

    /** Words after String.trim() (drops every char <= U+0020) split on \s+ (ASCII). */
    public static int countWords(String s) {
        String t = s.trim();
        return t.isEmpty() ? 0 : t.split("\\s+").length;
    }

    public static long checkedAdd(long a, long b) {
        return Math.addExact(a, b);
    }
}
