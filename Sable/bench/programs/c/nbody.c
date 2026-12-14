/* nbody.pas */
#include <stdio.h>
#define MaxB 200
#define Box 1048576
typedef struct { long long x, y, vx, vy, m; } Body;
static Body bodies[MaxB + 1];
static long long ax[MaxB + 1], ay[MaxB + 1];

static void Init(long long n) {
  long long i, s;
  s = 42;
  for (i = 1; i <= n; i++) {
    s = (s * 1103515245 + 12345) % 2147483648LL;
    bodies[i].x = s % Box;
    s = (s * 1103515245 + 12345) % 2147483648LL;
    bodies[i].y = s % Box;
    bodies[i].vx = 0;
    bodies[i].vy = 0;
    s = (s * 1103515245 + 12345) % 2147483648LL;
    bodies[i].m = s % 1000 + 1;
  }
}

static void Step(long long n) {
  long long i, j, dx, dy, d2;
  for (i = 1; i <= n; i++) {
    ax[i] = 0;
    ay[i] = 0;
  }
  for (i = 1; i <= n; i++)
    for (j = 1; j <= n; j++)
      if (i != j) {
        dx = bodies[j].x - bodies[i].x;
        dy = bodies[j].y - bodies[i].y;
        d2 = (dx * dx + dy * dy) / 4096 + 64;
        ax[i] = ax[i] + bodies[j].m * dx / d2;
        ay[i] = ay[i] + bodies[j].m * dy / d2;
      }
  for (i = 1; i <= n; i++) {
    Body *p = &bodies[i];
    p->vx = p->vx + ax[i] / 16;
    p->vy = p->vy + ay[i] / 16;
    p->x = (p->x + p->vx) % Box;
    if (p->x < 0) p->x = p->x + Box;
    p->y = (p->y + p->vy) % Box;
    if (p->y < 0) p->y = p->y + Box;
  }
}

static long long Abs(long long v) { return v < 0 ? -v : v; }

static long long Energy(long long n) {
  long long i, e;
  e = 0;
  for (i = 1; i <= n; i++) {
    Body *p = &bodies[i];
    e = (e + p->m * (Abs(p->vx) + Abs(p->vy)) + p->x + 3 * p->y) % 1000000007;
  }
  return e;
}

int main(void) {
  long long n, steps, t;
  if (scanf("%lld %lld", &n, &steps) != 2) return 1;
  Init(n);
  for (t = 1; t <= steps; t++) Step(n);
  printf("%lld\n", Energy(n));
  return 0;
}
