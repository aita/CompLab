#include "tayra.h"
// expect: 5:9: the index of ++ or -- must have no side effects
int f(int a[4]) {
  int i = 0;
  a[i++]++;
  return i;
}
