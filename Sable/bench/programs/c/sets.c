/* sets.pas -- set of 0..63 is one 64-bit word, set of Char is four words, as in Sable */
#include <stdio.h>
#include <stdint.h>
#define MaxV 20000
#define Deg 12
typedef uint64_t Colors;
typedef struct { uint64_t w[4]; } CharSet;
static long long adj[MaxV + 1][Deg + 1];
static long long color[MaxV + 1];
static long long seed;

static long long NextRand(long long m) {
  seed = (seed * 1103515245 + 12345) % 2147483648LL;
  return seed / 65536 % m;
}

static void MakeGraph(long long n) {
  long long v, k;
  for (v = 1; v <= n; v++)
    for (k = 1; k <= Deg; k++) adj[v][k] = NextRand(n) + 1;
}

static long long Greedy(long long n, long long start) {
  long long v, k, c, u, maxc, i;
  Colors used;
  maxc = 0;
  for (i = 1; i <= n; i++) color[i] = -1;
  for (i = 0; i <= n - 1; i++) {
    v = (start + i) % n + 1;
    used = 0;
    for (k = 1; k <= Deg; k++) {
      u = adj[v][k];
      if (color[u] >= 0) used = used | ((uint64_t)1 << color[u]);
    }
    c = 0;
    while ((used >> c) & 1) c = c + 1;
    color[v] = c;
    if (c > maxc) maxc = c;
  }
  return maxc + 1;
}

/* in place, as a C programmer writes them: the destination may be an operand */
static void set_union(CharSet *d, const CharSet *x, const CharSet *y) { for (int i = 0; i < 4; i++) d->w[i] = x->w[i] | y->w[i]; }
static void set_inter(CharSet *d, const CharSet *x, const CharSet *y) { for (int i = 0; i < 4; i++) d->w[i] = x->w[i] & y->w[i]; }
static void set_diff(CharSet *d, const CharSet *x, const CharSet *y) { for (int i = 0; i < 4; i++) d->w[i] = x->w[i] & ~y->w[i]; }
static void set_add(CharSet *s, int e) { s->w[e >> 6] |= (uint64_t)1 << (e & 63); }
static int set_in(int e, const CharSet *x) { return (x->w[e >> 6] >> (e & 63)) & 1; }
static int set_le(const CharSet *x, const CharSet *y) { for (int i = 0; i < 4; i++) if (x->w[i] & ~y->w[i]) return 0; return 1; }

static long long CharSets(long long rounds) {
  long long r, k, total;
  CharSet a, b, both, either, t;
  int ch;
  total = 0;
  for (r = 1; r <= rounds; r++) {
    a = (CharSet){{0, 0, 0, 0}};
    b = (CharSet){{0, 0, 0, 0}};
    for (k = 1; k <= 40; k++) {
      set_add(&a, NextRand(256));
      set_add(&b, NextRand(256));
    }
    set_inter(&both, &a, &b);
    set_union(&either, &a, &b);
    set_diff(&either, &either, &both);
    for (ch = 0; ch <= 255; ch++)
      if (set_in(ch, &both)) total = total + 3;
      else if (set_in(ch, &either)) total = total + 1;
    set_union(&t, &either, &both);
    if (set_le(&a, &t)) total = total + 1;
  }
  return total;
}

int main(void) {
  long long n, r, m, rep, check;
  if (scanf("%lld %lld %lld", &n, &r, &m) != 3) return 1;
  seed = 7;
  MakeGraph(n);
  check = 0;
  for (rep = 1; rep <= r; rep++) check = (check * 3 + Greedy(n, rep * 7919)) % 1000000007;
  printf("colours %lld, charsets %lld\n", check, CharSets(m));
  return 0;
}
