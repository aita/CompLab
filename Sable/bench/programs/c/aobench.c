/* aobench (Syoyo Fujita) with doubles: the C version of bench/programs/aobench.pas,
   written so that every operation is the Pascal's, in the same order. */
#include <math.h>
#include <stdio.h>

typedef struct { double x, y, z; } Vec;
typedef struct { double t; Vec p, n; int hit; } Hit;
typedef struct { Vec c; double r; } Sphere;

static Sphere spheres[3];
static Vec planeP, planeN;
static long long seed;
static long long w, h, nsub, nao;

static double rnd(void) {
    seed = (seed * 1103515245 + 12345) % 2147483648LL;
    return seed / 2147483648.0;
}

static void setv(Vec *v, double x, double y, double z) { v->x = x; v->y = y; v->z = z; }
static double dot(const Vec *a, const Vec *b) { return a->x * b->x + a->y * b->y + a->z * b->z; }

static void cross(Vec *c, const Vec *a, const Vec *b) {
    Vec r;
    r.x = a->y * b->z - a->z * b->y;
    r.y = a->z * b->x - a->x * b->z;
    r.z = a->x * b->y - a->y * b->x;
    *c = r;
}

static void normalize(Vec *c) {
    double len = sqrt(dot(c, c));
    if (fabs(len) > 1.0e-17) { c->x = c->x / len; c->y = c->y / len; c->z = c->z / len; }
}

static void ray_sphere(Hit *isect, const Vec *org, const Vec *dir, const Sphere *s) {
    Vec rs;
    rs.x = org->x - s->c.x; rs.y = org->y - s->c.y; rs.z = org->z - s->c.z;
    double b = dot(&rs, dir);
    double c = dot(&rs, &rs) - s->r * s->r;
    double d = b * b - c;
    if (d > 0.0) {
        double t = -b - sqrt(d);
        if (t > 0.0 && t < isect->t) {
            isect->t = t;
            isect->hit = 1;
            isect->p.x = org->x + dir->x * t;
            isect->p.y = org->y + dir->y * t;
            isect->p.z = org->z + dir->z * t;
            isect->n.x = isect->p.x - s->c.x;
            isect->n.y = isect->p.y - s->c.y;
            isect->n.z = isect->p.z - s->c.z;
            normalize(&isect->n);
        }
    }
}

static void ray_plane(Hit *isect, const Vec *org, const Vec *dir) {
    double d = -dot(&planeP, &planeN);
    double v = dot(dir, &planeN);
    if (fabs(v) >= 1.0e-17) {
        double t = -(dot(org, &planeN) + d) / v;
        if (t > 0.0 && t < isect->t) {
            isect->t = t;
            isect->hit = 1;
            isect->p.x = org->x + dir->x * t;
            isect->p.y = org->y + dir->y * t;
            isect->p.z = org->z + dir->z * t;
            isect->n = planeN;
        }
    }
}

static void trace(Hit *isect, const Vec *org, const Vec *dir) {
    isect->t = 1.0e17;
    isect->hit = 0;
    for (int i = 0; i <= 2; i++) ray_sphere(isect, org, dir, &spheres[i]);
    ray_plane(isect, org, dir);
}

static void ortho_basis(Vec *b0, Vec *b1, Vec *b2, const Vec *n) {
    *b2 = *n;
    setv(b1, 0, 0, 0);
    if (n->x < 0.6 && n->x > -0.6) b1->x = 1.0;
    else if (n->y < 0.6 && n->y > -0.6) b1->y = 1.0;
    else if (n->z < 0.6 && n->z > -0.6) b1->z = 1.0;
    else b1->x = 1.0;
    cross(b0, b1, b2);
    normalize(b0);
    cross(b1, b2, b0);
    normalize(b1);
}

static double ambient_occlusion(Hit *isect) {
    Vec b0, b1, b2, p, dir;
    Hit occ;
    long long occlusion = 0;
    ortho_basis(&b0, &b1, &b2, &isect->n);
    p.x = isect->p.x + 0.0001 * isect->n.x;
    p.y = isect->p.y + 0.0001 * isect->n.y;
    p.z = isect->p.z + 0.0001 * isect->n.z;
    for (long long j = 1; j <= nao; j++)
        for (long long i = 1; i <= nao; i++) {
            double theta = sqrt(rnd());
            double phi = 6.283185307179586 * rnd();
            double x = cos(phi) * theta;
            double y = sin(phi) * theta;
            double z = sqrt(1.0 - theta * theta);
            dir.x = x * b0.x + y * b1.x + z * b2.x;
            dir.y = x * b0.y + y * b1.y + z * b2.y;
            dir.z = x * b0.z + y * b1.z + z * b2.z;
            trace(&occ, &p, &dir);
            if (occ.hit) occlusion++;
        }
    return (double)(nao * nao - occlusion) / (double)(nao * nao);
}

static long long clamp(double f) {
    long long i = (long long)(f * 255.5);
    if (i < 0) i = 0;
    if (i > 255) i = 255;
    return i;
}

int main(void) {
    if (scanf("%lld %lld %lld %lld", &w, &h, &nsub, &nao) != 4) return 1;
    setv(&spheres[0].c, -2.0, 0.0, -3.5); spheres[0].r = 0.5;
    setv(&spheres[1].c, -0.5, 0.0, -3.0); spheres[1].r = 0.5;
    setv(&spheres[2].c, 1.0, 0.0, -2.2); spheres[2].r = 0.5;
    setv(&planeP, 0.0, -0.5, 0.0);
    setv(&planeN, 0.0, 1.0, 0.0);
    seed = 1;
    printf("P2\n%lld %lld\n255\n", w, h);
    for (long long y = 0; y < h; y++) {
        for (long long x = 0; x < w; x++) {
            double col = 0.0;
            for (long long v = 0; v < nsub; v++)
                for (long long u = 0; u < nsub; u++) {
                    double px = ((double)x + (double)u / (double)nsub - (double)w / 2.0) / ((double)w / 2.0);
                    double py = -(((double)y + (double)v / (double)nsub - (double)h / 2.0) / ((double)h / 2.0));
                    Vec org, dir;
                    Hit isect;
                    setv(&dir, px, py, -1.0);
                    normalize(&dir);
                    setv(&org, 0, 0, 0);
                    trace(&isect, &org, &dir);
                    if (isect.hit) col = col + ambient_occlusion(&isect);
                }
            if (x > 0) printf(" ");
            printf("%lld", clamp(col / (double)(nsub * nsub)));
        }
        printf("\n");
    }
    return 0;
}
