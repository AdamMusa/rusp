/* Windows: what Rusp's C takes from POSIX headers that Windows' (through
   Spinel's Windows layer) lack, in one place: getloadavg (-1, as the BSDs'
   and glibc's answer when the load average cannot be read);
   CLOCK_MONOTONIC_RAW (the monotonic clock is the performance counter,
   which no time adjustment slews); and what passing a descriptor over a
   Unix socket names (struct cmsghdr, the CMSG_ macros, SCM_RIGHTS), so
   that lib/rusp/server/elastic.rb compiles. Windows sends no descriptor
   that way: Spinel's sendmsg sends the data and drops the control part,
   and a Windows build serves in one process, where elastic workers never
   hand a connection over (docs/windows.md, worker processes, for
   WSADuplicateSocket).

   The wrappers of <stdlib.h>, <time.h> and <sys/socket.h> beside it
   include it after the system's header, for `rusp build` (lib/rusp/win32
   first on the include path); Fluxpinel's compile of an ffi_source takes
   it with -include. Only a Windows build reaches this file. */
#ifndef RUSP_WIN32_H
#define RUSP_WIN32_H
#include <stdlib.h>
#include <stddef.h>
#include <time.h>
#include <sys/socket.h>

static inline int getloadavg(double *avg, int n) {
  for (int i = 0; i < n; i++) avg[i] = 0;
  return -1;
}

#ifndef CLOCK_MONOTONIC_RAW
#define CLOCK_MONOTONIC_RAW CLOCK_MONOTONIC
#endif

struct cmsghdr { size_t cmsg_len; int cmsg_level; int cmsg_type; };
#define SCM_RIGHTS 0x01
#define RUSP_CMSG_ALIGN(n) (((size_t)(n) + sizeof(size_t) - 1) & ~(sizeof(size_t) - 1))
#define CMSG_DATA(c) ((unsigned char *)(c) + RUSP_CMSG_ALIGN(sizeof(struct cmsghdr)))
#define CMSG_SPACE(n) (RUSP_CMSG_ALIGN(sizeof(struct cmsghdr)) + RUSP_CMSG_ALIGN(n))
#define CMSG_LEN(n) (RUSP_CMSG_ALIGN(sizeof(struct cmsghdr)) + (n))
#define CMSG_FIRSTHDR(m) ((m)->msg_controllen >= sizeof(struct cmsghdr) ? (struct cmsghdr *)(m)->msg_control : (struct cmsghdr *)0)
#define CMSG_NXTHDR(m, c) \
  (((unsigned char *)(c) + RUSP_CMSG_ALIGN((c)->cmsg_len) + sizeof(struct cmsghdr) > \
    (unsigned char *)(m)->msg_control + (m)->msg_controllen) \
     ? (struct cmsghdr *)0 : (struct cmsghdr *)((unsigned char *)(c) + RUSP_CMSG_ALIGN((c)->cmsg_len)))
#endif
