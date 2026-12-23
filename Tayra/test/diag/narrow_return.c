#include "tayra.h"
// expect: 4:12: implicit narrowing from 'int' to 'i8' in return
i8 f(int y) {
  return y + 1;
}
