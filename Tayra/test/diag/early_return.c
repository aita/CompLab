#include "tayra.h"
// expect: 4:10: return is allowed only at the end of a function
int f(int x) {
  if (x) return 1;
  return 0;
}
