#include "tayra.h"
// expect: 4:3: call to undeclared function 'puts'
int f(int x) {
  puts(x);
  return x;
}
