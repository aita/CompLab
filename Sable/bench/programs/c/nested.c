/* nested.pas -- with GCC's nested functions, which, like Pascal's, reach the outer frame through a static chain */
#include <stdio.h>

static long long Run(long long n, long long r) {
  long long total, count, lo, hi, step, i, rep;

  void Setup(long long k) {
    lo = k % 7;
    hi = n + k % 5;
    step = 1 + k % 3;
  }

  void Accumulate(void) {
    long long j;
    long long Weight(long long x) {
      return x * step + lo;
    }
    j = lo;
    while (j < hi) {
      total = total + Weight(j);
      count = count + 1;
      j = j + step;
    }
  }

  long long Mix(long long x) {
    return (x * 31 + total) % 65521;
  }

  total = 0;
  count = 0;
  for (rep = 1; rep <= r; rep++) {
    Setup(rep);
    i = lo;
    while (i < hi) {
      total = (total + i * step) % 1000000007;
      i = i + step;
    }
    Accumulate();
    total = total % 1000000007;
    for (i = 1; i <= 100; i++) total = total + Mix(i);
  }
  return (total + count) % 1000000007;
}

int main(void) {
  long long n, r;
  if (scanf("%lld %lld", &n, &r) != 2) return 1;
  printf("%lld\n", Run(n, r));
  return 0;
}
