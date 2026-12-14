/* sieve.pas */
#include <stdio.h>
#include <stdbool.h>
#define MaxN 4000000
static bool flags[MaxN + 1];

static long long Primes(long long n) {
  long long i, j, count;
  for (i = 0; i <= n; i++) flags[i] = true;
  flags[0] = false;
  flags[1] = false;
  i = 2;
  while (i * i <= n) {
    if (flags[i]) {
      j = i * i;
      while (j <= n) {
        flags[j] = false;
        j = j + i;
      }
    }
    i = i + 1;
  }
  count = 0;
  for (i = 0; i <= n; i++)
    if (flags[i]) count = count + 1;
  return count;
}

int main(void) {
  long long n, r, rep, total;
  if (scanf("%lld %lld", &n, &r) != 2) return 1;
  total = 0;
  for (rep = 1; rep <= r; rep++) total = total + Primes(n - rep + 1);
  printf("%lld\n", total);
  return 0;
}
