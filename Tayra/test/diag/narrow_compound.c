#include "tayra.h"
// expect: 5:8: implicit narrowing from 'u16' to 'u8' in compound assignment
u8 f(u16 y) {
  u8 x = 0;
  x += y;
  return x;
}
