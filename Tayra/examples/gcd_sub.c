// Greatest common divisor by repeated subtraction: no divider, more
// iterations.
#include "tayra.h"

//! test a=48 b=18
//! test a=0 b=7
//! test a=1071 b=462
//! test a=rand(1,3000) b=rand(1,3000)

u32 gcd_sub(u32 a, u32 b) {
  u32 x = a, y = b;
  while (x != 0 && y != 0) {
    if (x > y)
      x = x - y;
    else
      y = y - x;
  }
  return x | y;
}
