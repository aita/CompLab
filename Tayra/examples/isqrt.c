// Integer square root, a bit at a time: control-dominated.
#include "tayra.h"

//! test x=0
//! test x=1
//! test x=4294967295
//! test x=1000000
//! test x=rand

u16 isqrt(u32 x) {
  u32 op = x, res = 0, one = 1u << 30;
  while (one > op)
    one >>= 2;
  while (one != 0) {
    if (op >= res + one) {
      op = op - (res + one);
      res = (res >> 1) + one;
    } else {
      res >>= 1;
    }
    one >>= 2;
  }
  return (u16)res;
}
