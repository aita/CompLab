#include "tayra.h"
// expect: 4:3: while loops are not pipelined in the first version of Tayra
int f(int x) {
  while (x > 0) {
#pragma tayra pipeline II=1
    x = x - 1;
  }
  return x;
}
