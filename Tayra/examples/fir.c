// An 8-tap FIR filter over streams: one sample in, one sum out, per
// iteration. The window is a set of registers (complete partition).
#include "tayra.h"

//! test xs=rand*24 n=24
//! test xs=[1,0,0,0,0,0,0,0,0,0] n=10
//! test n=0

void fir(tayra_stream_i16 *xs, tayra_stream_i32 *ys, u16 n) {
#pragma tayra resource mul=8
#pragma tayra partition variable=win complete
  static const i16 taps[8] = {3, -1, 4, 1, -5, 9, 2, -6};
  i16 win[8] = {0};
  for (u16 k = 0; k < n; k++) {
#pragma tayra pipeline II=1
    for (int j = 0; j < 7; j++) {
#pragma tayra unroll
      win[7 - j] = win[6 - j];
    }
    win[0] = tayra_read(xs);
    i32 s = 0;
    for (int j = 0; j < 8; j++) {
#pragma tayra unroll
      s += (i32)win[j] * taps[j];
    }
    tayra_write(ys, s);
  }
}
