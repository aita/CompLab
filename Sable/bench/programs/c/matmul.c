/* matmul.pas */
#include <stdio.h>
#define MaxN 300
typedef long long Matrix[MaxN][MaxN];
static Matrix a, b, c;

static void Fill(long long n, long long seed) {
  long long i, j, x;
  x = seed;
  for (i = 1; i <= n; i++)
    for (j = 1; j <= n; j++) {
      x = (x * 1103515245 + 12345) % 2147483648LL;
      a[i - 1][j - 1] = x % 1000 - 500;
      x = (x * 1103515245 + 12345) % 2147483648LL;
      b[i - 1][j - 1] = x % 1000 - 500;
    }
}

static void Multiply(long long n) {
  long long i, j, k, sum;
  for (i = 1; i <= n; i++)
    for (j = 1; j <= n; j++) {
      sum = 0;
      for (k = 1; k <= n; k++)
        sum = sum + a[i - 1][k - 1] * b[k - 1][j - 1];
      c[i - 1][j - 1] = sum;
    }
}

static long long Trace(long long n) {
  long long i, j, t;
  t = 0;
  for (i = 1; i <= n; i++)
    for (j = 1; j <= n; j++)
      t = (t * 31 + c[i - 1][j - 1]) % 1000000007;
  return t;
}

int main(void) {
  long long n, r, rep, check;
  if (scanf("%lld %lld", &n, &r) != 2) return 1;
  check = 0;
  for (rep = 1; rep <= r; rep++) {
    Fill(n, rep);
    Multiply(n);
    check = (check + Trace(n)) % 1000000007;
  }
  printf("%lld\n", check);
  return 0;
}
