#include "tayra.h"
// expect: 4:3: _BitInt(63) is out of range (2 to 62)
int f(void) {
  _BitInt(63) x = 0;
  return 0;
}
