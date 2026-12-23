#include "tayra.h"
// expect: 3:1: recursion is not supported (fact -> fact)
u32 fact(u32 n) {
  return n == 0 ? 1 : n * fact(n - 1);
}
