// Greatest common divisor by Euclid's algorithm: a while loop with a
// dynamic trip count, and one divider for %.
#include "tayra.h"

//! test a=48 b=18
//! test a=0 b=7
//! test a=1071 b=462
//! test a=rand b=rand
//! test a=rand(1,1000) b=rand(1,1000)

u32 gcd(u32 a, u32 b) {
  u32 x = a, y = b;
  while (y != 0) {
    u32 t = x % y;
    x = y;
    y = t;
  }
  return x;
}
