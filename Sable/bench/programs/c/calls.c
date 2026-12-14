/* calls.pas */
#include <stdio.h>

static long long Max(long long a, long long b) { if (a > b) return a; else return b; }
static long long Min(long long a, long long b) { if (a < b) return a; else return b; }
static long long Clamp(long long x, long long lo, long long hi) { return Max(lo, Min(x, hi)); }
static long long Hash3(long long a, long long b, long long c) { return (a * 31 + b) * 31 + c; }
static long long Gcd(long long a, long long b) { if (b == 0) return a; else return Gcd(b, a % b); }
static long long SumTo(long long n, long long acc) { if (n == 0) return acc; else return SumTo(n - 1, acc + n); }
static long long Poly(long long a, long long b, long long c, long long d, long long e, long long f) {
  return a * b + c * d + e * f;
}

static long long Work(long long n) {
  long long i, t;
  t = 0;
  for (i = 1; i <= n; i++) {
    t = t + Clamp(Hash3(i, t % 100, 7) % 1000, 100, 900);
    t = t + Gcd(i, 360);
    t = t + Poly(i, 2, t % 10, 3, i % 7, 5) % 100;
    if (i % 1000 == 0) t = t + SumTo(300, 0);
    t = t % 1000000007;
  }
  return t;
}

int main(void) {
  long long n;
  if (scanf("%lld", &n) != 1) return 1;
  printf("%lld\n", Work(n));
  return 0;
}
