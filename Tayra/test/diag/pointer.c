#include "tayra.h"
// expect: 4:11: pointers are not supported
int f(int x) {
  int y = *x;
  return y;
}
