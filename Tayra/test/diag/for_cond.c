#include "tayra.h"
// expect: 5:21: the condition must be 'i < bound'
int f(void) {
  int s = 0;
  for (int i = 0; i <= 3; i++) {
    s += i;
  }
  return s;
}
