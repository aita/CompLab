// The differential-equation solver of the HAL benchmark (Paulin and Knight
// 1989): y'' + 3xy' + 3y = 0 by Euler steps, in integers (with wrap-around).
// Its loop body has six multiplications with room to move: the classic
// case for force-directed scheduling.
#include "tayra.h"

//! test x0=0 y0=1 u0=2 dx=1 a=8
//! test x0=rand(-50,0) y0=rand(-9,9) u0=rand(-9,9) dx=rand(1,4) a=rand(1,40)
//! test x0=5 y0=3 u0=1 dx=2 a=1

i32 diffeq(i32 x0, i32 y0, i32 u0, i32 dx, i32 a) {
#pragma tayra resource mul=2
  i32 x = x0, y = y0, u = u0;
  while (x < a) {
#pragma tayra max_trip 64
    i32 x1 = x + dx;
    i32 u1 = u - 3 * x * u * dx - 3 * y * dx;
    i32 y1 = y + u * dx;
    x = x1;
    u = u1;
    y = y1;
  }
  return y;
}
