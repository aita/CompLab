// Population count of a 32-bit word: unrolled into an adder tree of bits.
#include "tayra.h"

//! test x=0
//! test x=4294967295
//! test x=rand
//! test x=rand

u6 popcount(u32 x) {
  u6 n = 0;
  for (int i = 0; i < 32; i++) {
#pragma tayra unroll
    n += TAYRA_BIT(x, i);
  }
  return n;
}
