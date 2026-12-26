/* it's ( */
#include <stdio.h>
#define BEGIN {
#define JOIN(a, b) \
    a ## b (
#ifdef _WIN32
int run(void) {
#else
int run(int fd) {
#endif
    char c = '{', q = '\'', d = '"';
    const char *s = "a \"b\" \
        it's (";
    return printf("%c%c%c%s", c, q, d, s); // don't (
}
#if 0
this isn't code (
#endif
