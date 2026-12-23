#include "tayra.h"
// expect: 4:12: shift count 8 is out of range for 'u8'
u8 f(u8 x) {
  return x << 8;
}
