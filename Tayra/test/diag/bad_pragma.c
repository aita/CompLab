#include "tayra.h"
// expect: 6:1: 'frobnicate' is not a loop directive (or is malformed)
int f(void) {
  int s = 0;
  for (int i = 0; i < 4; i++) {
#pragma tayra frobnicate
    s += i;
  }
  return s;
}
