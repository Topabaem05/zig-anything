package demo.coll

/** Nullable and collection types: Int?, String?, List<T>, Map<String, T>. */
fun total(xs: List<Int>): Long = xs.sumOf { it.toLong() }

fun lengths(m: Map<String, String>): Map<String, Int> = m.mapValues { it.value.length }

fun orZero(x: Int?): Int = x ?: 0

fun greet(name: String?): String = if (name == null) "hello, nobody" else "hello, $name"

fun firstOrNull(xs: List<String>): String? = xs.firstOrNull()

fun evens(xs: List<Int>): List<Int> {
    require(xs.size <= 100) { "too many" }
    return xs.filter { it % 2 == 0 }
}
