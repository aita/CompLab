#include "tayra.h"
// expect: 3:1: global variables are not supported
int g = 3;
int f(void) {
  return g;
}
