// Bitonic sorting network for eight values. Every loop is unrolled and the
// working array is partitioned into registers, so the network is a set of
// compare-and-swap units.
#include "tayra.h"

//! test v=[5,3,8,1,9,2,7,4]
//! test v=rand
//! test v=rand(-3,3)

void sort8(i16 v[8]) {
#pragma tayra partition variable=r complete
  i16 r[8] = {0};
  for (int i = 0; i < 8; i++) {
#pragma tayra unroll
    r[i] = v[i];
  }
  for (int p = 1; p < 4; p++) {
#pragma tayra unroll
    for (int t = 0; t < p; t++) {
#pragma tayra unroll
      for (int i = 0; i < 8; i++) {
#pragma tayra unroll
        int l = i ^ (1 << (p - 1 - t));
        if (l > i) {
          bool up = (i & (1 << p)) == 0;
          i16 x = r[i], y = r[l];
          if ((x > y) == up) {
            r[i] = y;
            r[l] = x;
          }
        }
      }
    }
  }
  for (int i = 0; i < 8; i++) {
#pragma tayra unroll
    v[i] = r[i];
  }
}
