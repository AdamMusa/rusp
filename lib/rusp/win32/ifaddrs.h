/* Windows: no <ifaddrs.h>. getifaddrs answers no interfaces (-1, *ifap
   NULL), so a host is this machine when it is localhost or a loopback
   address; one of the machine's other addresses counts as another
   machine. Only a Windows build reaches this file (lib/rusp/win32 on its
   include path). */
#ifndef RUSP_WIN32_IFADDRS_H
#define RUSP_WIN32_IFADDRS_H
#include <stddef.h>
#include <sys/socket.h>

struct ifaddrs {
  struct ifaddrs *ifa_next;
  char *ifa_name;
  unsigned int ifa_flags;
  struct sockaddr *ifa_addr;
  struct sockaddr *ifa_netmask;
  struct sockaddr *ifa_dstaddr;
  void *ifa_data;
};

static inline int getifaddrs(struct ifaddrs **ifap) {
  if (ifap) *ifap = NULL;
  return -1;
}

static inline void freeifaddrs(struct ifaddrs *ifa) { (void)ifa; }
#endif
