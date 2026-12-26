#pragma once
#if defined(A) && \
    defined(B)
struct S {
#elif defined(C)
struct S : T {
#else
struct S : U {
#endif
  int x;
};
