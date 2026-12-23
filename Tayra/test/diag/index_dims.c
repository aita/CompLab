#include "tayra.h"
// expect: 4:11: array 'a' has 2 dimension(s), indexed with 1
int f(const int a[4][4]) {
  return a[1];
}
