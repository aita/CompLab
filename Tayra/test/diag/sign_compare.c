#include "tayra.h"
// expect: 4:12: comparison of integers of different signs: 'u32' and 'int'
int f(u32 a, int b) {
  return a < b;
}
