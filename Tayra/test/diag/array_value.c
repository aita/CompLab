#include "tayra.h"
// expect: 4:11: array 'a' used as a value
int f(const int a[4]) {
  int b = a;
  return b;
}
