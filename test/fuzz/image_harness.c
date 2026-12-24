/* Mutation fuzzer for the image codec (lib/facet/storage/image.rb), compiled
   with ASan+UBSan by test/fuzz/image.rb. Seeds: the files given, plus each
   re-encoded by the codec in every output format. Reports inputs slower than SLOW_MS.
   usage: image_harness ITERS SEED SLOW_MS FILE... */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "imgc.c" /* the codec, extracted from lib/facet/storage/image.rb by test/fuzz/image.rb */

static uint64_t rs = 88172645463325252ull;
static uint64_t rnd(void) { rs ^= rs << 13; rs ^= rs >> 7; rs ^= rs << 17; return rs; }
typedef struct { uint8_t *p; size_t n; } blob;
static blob seeds[4096]; static int ns = 0;
static void add(const uint8_t *p, size_t n) { if (ns < 4096 && n) { seeds[ns].p = malloc(n); memcpy(seeds[ns].p, p, n); seeds[ns].n = n; ns++; } }
static double now_ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1e3 + t.tv_nsec / 1e6; }

int main(int argc, char **argv) {
  long iters = atol(argv[1]); rs ^= (uint64_t)atol(argv[2]) * 0x9e3779b97f4a7c15ull;
  double slow = argc > 3 ? atof(argv[3]) : 2000;
  for (int i = 4; i < argc; i++) {
    FILE *f = fopen(argv[i], "rb"); if (!f) continue;
    static uint8_t buf[1 << 22]; size_t n = fread(buf, 1, sizeof buf, f); fclose(f);
    add(buf, n);
    for (int fmt = 1; fmt <= 4; fmt++) {
      const char *o = facet_image_resize((const char *)buf, (long)n, 37, 23, fmt);
      if (sp_ffi_bin_len > 0) add((const uint8_t *)o, (size_t)sp_ffi_bin_len);
    }
  }
  int nseed = ns;
  fprintf(stderr, "%d seeds (%d with re-encodes)\n", argc - 4, nseed);
  static uint8_t d[1 << 20];
  long okc = 0;
  for (long it = 0; it < iters; it++) {
    blob *s = &seeds[rnd() % ns];
    size_t n = s->n < sizeof d ? s->n : sizeof d;
    memcpy(d, s->p, n);
    int k = 1 + (int)(rnd() % 8);
    while (k--) {
      size_t i = n ? rnd() % n : 0;
      switch (rnd() % 9) {
      case 0: if (n) d[i] = (uint8_t)rnd(); break;
      case 1: if (n) d[i] ^= (uint8_t)(1 << (rnd() % 8)); break;
      case 2: if (n > 1) n = i + 1; break;
      case 3: if (n + 4 < sizeof d) { memmove(d + i + 4, d + i, n - i); uint32_t v = (uint32_t)rnd(); if (rnd() & 1) v = 0xffffffffu >> (rnd() % 32); memcpy(d + i, &v, 4); n += 4; } break;
      case 4: if (n) { size_t l = 1 + rnd() % 64; if (i + l > n) l = n - i; memmove(d + i, d + i + l, n - i - l); n -= l; } break;
      case 5: if (n && n + 64 < sizeof d) { size_t l = 1 + rnd() % 32; if (i + l > n) l = n - i; memmove(d + i + l, d + i, n - i); n += l; } break;
      case 6: { blob *o = &seeds[rnd() % ns]; size_t j = rnd() % o->n, l = o->n - j; if (i + l > sizeof d) l = sizeof d - i; memcpy(d + i, o->p + j, l); n = i + l; } break;
      case 7: if (n > 2) { d[i] = 0xff; } break;
      default: if (n > 8) { size_t a = rnd() % n, b = rnd() % n; uint8_t t = d[a]; d[a] = d[b]; d[b] = t; } break;
      }
    }
    long bw = 1 + (long)(rnd() % 300), bh = 1 + (long)(rnd() % 300);
    if (rnd() % 16 == 0) { bw = 16383; bh = 16383; }
    double t0 = now_ms();
    const char *o = facet_image_resize((const char *)d, (long)n, bw, bh, 1 + (long)(rnd() % 4));
    if (sp_ffi_bin_len > 0) { okc++; if (ns < 4096 && rnd() % 64 == 0) add((const uint8_t *)o, (size_t)sp_ffi_bin_len); }
    if (rnd() % 8 == 0) {
      if (getenv("FI_DUMP")) { FILE *f = fopen("last.bin", "wb"); fwrite(d, 1, n, f); fclose(f); }
      facet_image_size((const char *)d, (long)n);
    }
    double dt = now_ms() - t0;
    if (dt > slow) {
      char path[64]; snprintf(path, sizeof path, "slow-%ld.bin", it);
      FILE *f = fopen(path, "wb"); fwrite(d, 1, n, f); fclose(f);
      fprintf(stderr, "slow input (%.0f ms, box %ldx%ld): %s\n", dt, bw, bh, path);
    }
    if ((it + 1) % 100000 == 0) fprintf(stderr, "%ld inputs, %ld decoded+encoded, %d seeds\n", it + 1, okc, ns);
  }
  fprintf(stderr, "done: %ld inputs, %ld decoded+encoded\n", iters, okc);
  return 0;
}
