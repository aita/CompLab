// Dot product of two 64-element vectors in external memories.
#include "tayra.h"

//! test a=iota b=iota
//! test a=rand b=rand
//! test a=[-32768,-32768,32767] b=[-32768,32767,32767]

i40 dot(const i16 a[64], const i16 b[64]) {
#pragma tayra resource mul=1 add=2
#pragma tayra ram variable=a ports=1
  i40 acc = 0;
  for (int i = 0; i < 64; i++) {
#pragma tayra pipeline II=1
    acc += (i32)a[i] * b[i];
  }
  return acc;
}
