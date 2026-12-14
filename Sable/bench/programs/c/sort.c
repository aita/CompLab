/* sort.pas */
#include <stdio.h>
#define MaxN 1000000
static long long a[MaxN + 1], b[MaxN + 1];   /* index 0 unused, as in array[1..MaxN] */

static void Fill(long long n, long long seed) {
  long long i, x;
  x = seed;
  for (i = 1; i <= n; i++) {
    x = (x * 1103515245 + 12345) % 2147483648LL;
    a[i] = x % 1000000;
    b[i] = a[i];
  }
}

static void QuickSort(long long lo, long long hi) {
  long long i, j, p, t;
  while (lo < hi) {
    p = a[(lo + hi) / 2];
    i = lo;
    j = hi;
    do {
      while (a[i] < p) i = i + 1;
      while (a[j] > p) j = j - 1;
      if (i <= j) {
        t = a[i]; a[i] = a[j]; a[j] = t;
        i = i + 1;
        j = j - 1;
      }
    } while (!(i > j));
    if (j - lo < hi - i) {
      QuickSort(lo, j);
      lo = i;
    } else {
      QuickSort(i, hi);
      hi = j;
    }
  }
}

static void SiftDown(long long start, long long stop) {
  long long root, child, t;
  root = start;
  while (2 * root <= stop) {
    child = 2 * root;
    if (child < stop && b[child] < b[child + 1]) child = child + 1;
    if (b[root] < b[child]) {
      t = b[root]; b[root] = b[child]; b[child] = t;
      root = child;
    } else
      return;
  }
}

static void HeapSort(long long n) {
  long long i, t;
  for (i = n / 2; i >= 1; i--) SiftDown(i, n);
  for (i = n; i >= 2; i--) {
    t = b[1]; b[1] = b[i]; b[i] = t;
    SiftDown(1, i - 1);
  }
}

static long long Verify(long long n) {
  long long i, h;
  h = 0;
  for (i = 1; i <= n; i++) {
    if (a[i] != b[i]) h = h + 1000000;
    if (i > 1 && a[i - 1] > a[i]) h = h + 1000;
    h = (h * 7 + a[i]) % 1000000007;
  }
  return h;
}

int main(void) {
  long long n, r, rep, check;
  if (scanf("%lld %lld", &n, &r) != 2) return 1;
  check = 0;
  for (rep = 1; rep <= r; rep++) {
    Fill(n, rep);
    QuickSort(1, n);
    HeapSort(n);
    check = (check + Verify(n)) % 1000000007;
  }
  printf("%lld\n", check);
  return 0;
}
