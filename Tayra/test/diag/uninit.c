#include "tayra.h"
// expect: 4:7: variable 'x' must be initialized
int f(void) {
  int x;
  return x;
}
