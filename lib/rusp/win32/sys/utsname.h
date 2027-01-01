/* Windows: no <sys/utsname.h>. uname(2) as the telemetry report reads it
   (lib/rusp/telemetry/native.rb): the system's name, this machine's host
   name and its architecture; the release and version are left empty.
   Only a Windows build reaches this file (lib/rusp/win32 on its include
   path). */
#ifndef RUSP_WIN32_SYS_UTSNAME_H
#define RUSP_WIN32_SYS_UTSNAME_H
#include <string.h>
#include <unistd.h>

struct utsname { char sysname[65], nodename[65], release[65], version[65], machine[65]; };

static inline int uname(struct utsname *u) {
  memset(u, 0, sizeof *u);
  strcpy(u->sysname, "Windows");
  if (gethostname(u->nodename, sizeof u->nodename) != 0) u->nodename[0] = 0;
#if defined(__x86_64__) || defined(_M_X64)
  strcpy(u->machine, "x86_64");
#elif defined(__aarch64__) || defined(_M_ARM64)
  strcpy(u->machine, "arm64");
#endif
  return 0;
}
#endif
