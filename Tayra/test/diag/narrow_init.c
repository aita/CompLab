#include "tayra.h"
// expect: 4:10: implicit narrowing from 'u16' to 'u8' in initialization
u8 f(u16 y) {
  u8 x = y;
  return x;
}
