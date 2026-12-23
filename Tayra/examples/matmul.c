// 8x8 matrix product. The middle loop is pipelined and the inner one
// unrolled, so one iteration reads a row of a and a column of b: the
// partitions give each of them eight banks.
#include "tayra.h"

//! test a=iota b=iota
//! test a=rand b=rand

void matmul(const i16 a[8][8], const i16 b[8][8], i40 c[8][8]) {
#pragma tayra resource mul=8
#pragma tayra partition variable=a cyclic factor=8 dim=2
#pragma tayra partition variable=b cyclic factor=8 dim=1
  for (int i = 0; i < 8; i++) {
    for (int j = 0; j < 8; j++) {
#pragma tayra pipeline II=1
      i40 s = 0;
      for (int k = 0; k < 8; k++) {
#pragma tayra unroll
        s += (i32)a[i][k] * b[k][j];
      }
      c[i][j] = s;
    }
  }
}
