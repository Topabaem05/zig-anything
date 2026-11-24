package demo.kt

/** Kotlin top-level functions compile to static methods of demo.kt.TextKitKt. */
fun floorMod(a: Int, b: Int): Int = Math.floorMod(a, b)

fun checkedAdd(a: Long, b: Long): Long = Math.addExact(a, b)

fun clamp(x: Double, lo: Double, hi: Double): Double {
    require(lo <= hi) { "lo > hi" }
    return if (x < lo) lo else if (x > hi) hi else x
}

fun cumsum(xs: IntArray): IntArray {
    val out = IntArray(xs.size)
    var s = 0
    for (i in xs.indices) {
        s += xs[i]
        out[i] = s
    }
    return out
}

fun countWords(s: String): Int = s.split(Regex("\\s+")).count { it.isNotEmpty() }

fun repeatWord(s: String, n: Int): String {
    require(n in 0..1000) { "count out of range: $n" }
    return s.repeat(n)
}

private fun helper(): Int = 1

fun <T> identity(x: T): T = x

fun String.shout(): String = uppercase()
