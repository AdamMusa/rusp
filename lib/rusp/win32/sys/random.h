/* Windows: no <sys/random.h>. getrandom(2) over getentropy, which
   Spinel's Windows layer answers from BCryptGenRandom (the system's
   CSPRNG), at most 256 bytes a call as getentropy takes them. Only a
   Windows build reaches this file (lib/rusp/win32 on its include path). */
#ifndef RUSP_WIN32_SYS_RANDOM_H
#define RUSP_WIN32_SYS_RANDOM_H
#include <stddef.h>
#include <stdlib.h>
#include <sys/types.h>

#define GRND_NONBLOCK 0x01
#define GRND_RANDOM   0x02

static inline ssize_t getrandom(void *buf, size_t n, unsigned int flags) {
  (void)flags;
  unsigned char *p = (unsigned char *)buf;
  size_t left = n;
  while (left > 0) {
    size_t k = left > 256 ? 256 : left;
    if (getentropy(p, k) != 0) return -1;
    p += k;
    left -= k;
  }
  return (ssize_t)n;
}
#endif
