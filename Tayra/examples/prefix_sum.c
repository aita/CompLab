// In-place prefix sum. Iteration i reads what iteration i-1 wrote, so the
// recurrence through memory (RecMII), not the request, sets the II.
#include "tayra.h"

//! test a=iota
//! test a=rand(-1000,1000)

void prefix_sum(i32 a[64]) {
#pragma tayra ram variable=a ports=2
  for (int i = 1; i < 64; i++) {
#pragma tayra pipeline II=1
    a[i] = a[i] + a[i - 1];
  }
}
