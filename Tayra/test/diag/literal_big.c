#include "tayra.h"
// expect: 4:10: integer constant 3000000000 does not fit in 'int' or 'unsigned int'
int f(void) {
  return 3000000000;
}
