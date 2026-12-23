#include "tayra.h"
// expect: 4:3: 'switch' is not supported
int f(int x) {
  switch (x) {}
  return 0;
}
