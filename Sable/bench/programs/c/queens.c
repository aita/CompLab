/* queens.pas */
#include <stdio.h>
#include <stdbool.h>
#define MaxN 16
static bool col[MaxN + 1];
static bool up[2 * MaxN + 1];
static bool down_[2 * MaxN + 1];   /* index r - c + MaxN */
static long long n, solutions;

static void Place(long long r) {
  long long c;
  for (c = 1; c <= n; c++)
    if (!col[c] && !up[r + c] && !down_[r - c + MaxN]) {
      if (r == n)
        solutions = solutions + 1;
      else {
        col[c] = true; up[r + c] = true; down_[r - c + MaxN] = true;
        Place(r + 1);
        col[c] = false; up[r + c] = false; down_[r - c + MaxN] = false;
      }
    }
}

int main(void) {
  if (scanf("%lld", &n) != 1) return 1;
  solutions = 0;
  Place(1);
  printf("%lld queens: %lld solutions\n", n, solutions);
  return 0;
}
