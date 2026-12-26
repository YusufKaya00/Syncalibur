/* outer /* nested ( */ still a comment ( */
fun main() {
    val map = mapOf("a" to "b")
    val open = '('
    println("it's ${map["a"]} and ${map.map { (k, v) -> "$k{$v" }}")
    println("""raw "text" with \ and { and "quote"""")
    val `a name with (` = 1 // don't {
}
