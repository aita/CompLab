#include "tayra.h"
// expect: 4:10: constant 300 does not fit in 'u8' in initialization
u8 f(void) {
  u8 x = 300;
  return x;
}
