/* fib.pas */
#include <stdio.h>

static long long Fib(long long n) {
  if (n < 2) return n;
  else return Fib(n - 1) + Fib(n - 2);
}

static long long Ack(long long m, long long n) {
  if (m == 0) return n + 1;
  else if (n == 0) return Ack(m - 1, 1);
  else return Ack(m - 1, Ack(m, n - 1));
}

int main(void) {
  long long n, am, an;
  if (scanf("%lld %lld %lld", &n, &am, &an) != 3) return 1;
  printf("fib(%lld) = %lld\n", n, Fib(n));
  printf("ack(%lld, %lld) = %lld\n", am, an, Ack(am, an));
  return 0;
}
