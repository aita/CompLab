#include "tayra.h"
// expect: 6:5: cannot assign to 'i' (a for loop's counter or a const)
int f(void) {
  int s = 0;
  for (int i = 0; i < 3; i++) {
    i = 5;
  }
  return s;
}
