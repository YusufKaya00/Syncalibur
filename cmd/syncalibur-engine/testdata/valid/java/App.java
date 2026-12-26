/* it's ( */
package app;

public class App {
    static final char OPEN = '{', QUOTE = '\'', DQ = '"', U = '\u0028';
    static final String JSON = """
        {"it's": "(", "x": \"""}
        """;

    // don't (
    public static void main(String[] args) {
        System.out.println("(" + OPEN + "\"" + JSON);
    }
}
