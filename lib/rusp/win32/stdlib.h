/* Windows: the C library's <stdlib.h> (through Spinel's Windows layer),
   and getloadavg, which Windows does not have: it answers -1, as the BSDs'
   and glibc's do when the load average cannot be read. Only a Windows
   build reaches this file (lib/rusp/win32 on its include path). */
#include_next <stdlib.h>
#ifndef RUSP_WIN32_STDLIB_H
#define RUSP_WIN32_STDLIB_H
static inline int getloadavg(double *avg, int n) {
  for (int i = 0; i < n; i++) avg[i] = 0;
  return -1;
}
#endif
