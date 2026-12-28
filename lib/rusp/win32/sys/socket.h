/* Windows: Spinel's <sys/socket.h>, with what passing a descriptor over a
   Unix socket names (struct cmsghdr, the CMSG_ macros, SCM_RIGHTS), so
   that lib/rusp/server/elastic.rb compiles. Windows sends no descriptor
   that way: Spinel's sendmsg sends the data and drops the control part,
   and a Windows build serves in one process, where elastic workers never
   hand a connection over (docs/windows.md, worker processes, for
   WSADuplicateSocket). Only a Windows build reaches this file
   (lib/rusp/win32 on its include path). */
#include_next <sys/socket.h>
#ifndef RUSP_WIN32_SYS_SOCKET_H
#define RUSP_WIN32_SYS_SOCKET_H
#include <stddef.h>

struct cmsghdr { socklen_t cmsg_len; int cmsg_level; int cmsg_type; };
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
