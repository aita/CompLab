#include "tayra.h"
// expect: 3:8: stream 'xs' is both read and written
void f(tayra_stream_i16 *xs) {
  i16 v = tayra_read(xs);
  tayra_write(xs, v);
}
