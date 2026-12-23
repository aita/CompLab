#include "tayra.h"
// expect: 5:4: cannot assign to an element of const array 't'
static const int t[2] = {1, 2};
int f(void) {
  t[0] = 3;
  return t[1];
}
