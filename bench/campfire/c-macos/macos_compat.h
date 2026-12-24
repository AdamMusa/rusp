/* Forced include (clang -include) for building once-campfire-c on macOS without
 * editing its sources. Only Linux APIs the port calls and macOS 27 lacks are
 * shimmed here; epoll/eventfd come from Homebrew's epoll-shim (kqueue). See
 * README.md beside this file for the list and the reasons. */
#ifndef CF_MACOS_COMPAT_H
#define CF_MACOS_COMPAT_H
#ifdef __APPLE__

/* The Makefile compiles with -D_POSIX_C_SOURCE=200809L, which on Darwin hides
 * the BSD/Darwin extensions glibc exposes under _GNU_SOURCE (MSG_NOSIGNAL,
 * arc4random, ...). _DARWIN_C_SOURCE re-enables them. */
#ifndef _DARWIN_C_SOURCE
#define _DARWIN_C_SOURCE 1
#endif

#include <errno.h>
#include <fcntl.h>
#include <stddef.h>
#include <sys/random.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <unistd.h>

/* ---- SOCK_NONBLOCK / SOCK_CLOEXEC on socket(), and accept4() ------------
 * Linux applies the flags atomically at creation; here they are applied with
 * fcntl right after. The only observable difference is the window in which
 * a concurrent fork+exec could inherit the fd before FD_CLOEXEC is set. */
#ifndef SOCK_CLOEXEC
#define SOCK_CLOEXEC 0x10000000
#endif
#ifndef SOCK_NONBLOCK
#define SOCK_NONBLOCK 0x20000000
#endif

static inline int cf_compat_sock_flags(int fd, int flags) {
    if (flags & SOCK_CLOEXEC) {
        int fdf = fcntl(fd, F_GETFD);
        if (fdf < 0 || fcntl(fd, F_SETFD, fdf | FD_CLOEXEC) < 0) return -1;
    }
    if (flags & SOCK_NONBLOCK) {
        int fl = fcntl(fd, F_GETFL);
        if (fl < 0 || fcntl(fd, F_SETFL, fl | O_NONBLOCK) < 0) return -1;
    }
    return 0;
}

static inline int cf_compat_socket(int domain, int type, int protocol) {
    int flags = type & (SOCK_CLOEXEC | SOCK_NONBLOCK);
    int fd = socket(domain, type & ~(SOCK_CLOEXEC | SOCK_NONBLOCK), protocol);
    if (fd < 0 || flags == 0) return fd;
    if (cf_compat_sock_flags(fd, flags) != 0) {
        int e = errno;
        (void)close(fd);
        errno = e;
        return -1;
    }
    return fd;
}
#define socket(d, t, p) cf_compat_socket((d), (t), (p))

static inline int accept4(int fd, struct sockaddr *addr, socklen_t *len,
                          int flags) {
    if (flags & ~(SOCK_CLOEXEC | SOCK_NONBLOCK)) {
        errno = EINVAL;
        return -1;
    }
    int c = accept(fd, addr, len);
    if (c < 0 || flags == 0) return c;
    if (cf_compat_sock_flags(c, flags) != 0) {
        int e = errno;
        (void)close(c);
        errno = e;
        return -1;
    }
    return c;
}

/* ---- getrandom(2) ---------------------------------------------------------
 * Darwin's kernel entropy call is getentropy(2) (at most 256 bytes a call).
 * Like getrandom without GRND_NONBLOCK on an initialised pool it fills the
 * whole buffer or fails with errno set. */
#ifndef GRND_NONBLOCK
#define GRND_NONBLOCK 0x01
#endif
#ifndef GRND_RANDOM
#define GRND_RANDOM 0x02
#endif
static inline ssize_t getrandom(void *buf, size_t len, unsigned int flags) {
    (void)flags;
    unsigned char *p = buf;
    size_t done = 0;
    while (done < len) {
        size_t n = len - done > 256 ? 256 : len - done;
        if (getentropy(p + done, n) != 0) return done ? (ssize_t)done : -1;
        done += n;
    }
    return (ssize_t)done;
}

/* ---- memrchr(3) (GNU extension, not in Darwin libc) ---------------------- */
static inline void *memrchr(const void *s, int c, size_t n) {
    const unsigned char *p = (const unsigned char *)s + n;
    while (n--) {
        if (*--p == (unsigned char)c) return (void *)p;
    }
    return NULL;
}

#endif /* __APPLE__ */
#endif /* CF_MACOS_COMPAT_H */
