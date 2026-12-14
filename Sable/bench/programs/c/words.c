/* words.pas -- ShortStrings as in Sable's runtime: byte 0 is the length */
#include <stdio.h>
#define HashSize 4096
typedef unsigned char Str[256];
static long long counts[HashSize];
static long long seed;

/* __rt_str_assign, __rt_str_concat and __rt_str_pos of runtime/rt.s */
static void str_assign(unsigned char *dst, int max, const unsigned char *src) {
  int n = src[0] <= max ? src[0] : max;
  dst[0] = n;
  for (int k = 1; k <= n; k++) dst[k] = src[k];
}
static void str_concat(unsigned char *dst, const unsigned char *a, const unsigned char *b) {
  int n = 0;
  for (int k = 1; k <= a[0]; k++) dst[++n] = a[k];
  for (int k = 1; k <= b[0] && n < 255; k++) dst[++n] = b[k];
  dst[0] = n;
}
static long long str_pos(const unsigned char *sub, const unsigned char *s) {
  int m = sub[0], n = s[0];
  if (m == 0) return 0;
  for (int i = 1; i + m - 1 <= n; i++) {
    int k = 0;
    while (k < m && sub[k + 1] == s[i + k]) k++;
    if (k == m) return i;
  }
  return 0;
}
/* s := s + c */
static void append_char(unsigned char *s, int c) {
  Str one, t;
  one[0] = 1; one[1] = c;
  str_concat(t, s, one);
  str_assign(s, 255, t);
}

static int in_letters(int c) { return c >= 'a' && c <= 'z'; }
static int in_vowels(int c) { return c == 'a' || c == 'e' || c == 'i' || c == 'o' || c == 'u'; }

static long long NextRand(long long m) {
  seed = (seed * 1103515245 + 12345) % 2147483648LL;
  return seed / 65536 % m;
}

static void MakeLine(unsigned char *s) {
  long long len, k;
  s[0] = 0;
  while (s[0] < 200) {
    len = NextRand(8) + 1;
    for (k = 1; k <= len; k++) append_char(s, 'a' + NextRand(26));
    append_char(s, ' ');
  }
}

static long long Hash(const unsigned char *w) {
  long long k, h;
  h = 0;
  for (k = 1; k <= w[0]; k++) h = (h * 31 + w[k]) % HashSize;
  return h;
}

static void Scan(const unsigned char *s, long long *words, long long *vowels, long long *longest) {
  long long i, h;
  Str w;
  unsigned char c;
  w[0] = 0;
  for (i = 1; i <= s[0]; i++) {
    c = s[i];
    if (in_letters(c)) {
      append_char(w, c);
      if (in_vowels(c)) *vowels = *vowels + 1;
    } else if (w[0] > 0) {
      *words = *words + 1;
      if (w[0] > *longest) *longest = w[0];
      h = Hash(w);
      counts[h] = counts[h] + 1;
      w[0] = 0;
    }
  }
}

int main(void) {
  long long n, i, words, vowels, longest, qu, best, sum;
  static Str line;
  static const Str quv = {2, 'q', 'u'};
  if (scanf("%lld", &n) != 1) return 1;
  seed = 1;
  words = 0; vowels = 0; longest = 0; qu = 0;
  for (i = 1; i <= n; i++) {
    MakeLine(line);
    Scan(line, &words, &vowels, &longest);
    if (str_pos(quv, line) > 0) qu = qu + 1;
  }
  best = 0; sum = 0;
  for (i = 0; i < HashSize; i++) {
    if (counts[i] > counts[best]) best = i;
    sum = (sum * 3 + counts[i]) % 1000000007;
  }
  printf("%lld words, %lld vowels, longest %lld, qu in %lld lines\n", words, vowels, longest, qu);
  printf("busiest bucket %lld (%lld), checksum %lld\n", best, counts[best], sum);
  return 0;
}
