# once-campfire-c on macOS (no source edits)

The C port (`bench/campfire-ports/c`, `873a51f`) targets Linux. It builds and runs natively on
macOS 27 arm64 without changes to `src/` or the `Makefile`. The build uses three things:

- Homebrew `epoll-shim` (0.0.20240608), which implements `epoll_*` and `eventfd` on kqueue.
- `macos_compat.h`, passed with `clang -include`. It shims four Linux calls that Darwin lacks.
- Make-variable overrides on the command line: `MODE_CFLAGS` and `MODE_LDFLAGS`.

## Shims in `macos_compat.h`

| Linux API | Used at | macOS replacement | Semantic difference |
|---|---|---|---|
| `_GNU_SOURCE` visibility | every TU (`-D_POSIX_C_SOURCE=200809L`) | `#define _DARWIN_C_SOURCE 1` | none. On Darwin, `_POSIX_C_SOURCE` hides the BSD extensions (for example `MSG_NOSIGNAL`), and this re-enables them. |
| `SOCK_CLOEXEC` / `SOCK_NONBLOCK` on `socket()` | `main.c` listener | `socket()` wrapper macro: create the socket, then `fcntl(F_SETFD/F_SETFL)` | Not atomic. A concurrent fork+exec could inherit the fd in the gap between the two calls. The listener is created before any threads exist, so in practice nothing changes. |
| `accept4(fd, …, SOCK_NONBLOCK\|SOCK_CLOEXEC)` | `http/loop.c` accept path | `accept()`, then the same two `fcntl` calls | Two extra syscalls per accepted connection. The same CLOEXEC window applies, and media jobs do fork/exec (`storage/process.c`). That code closes every fd above 2 in the child before `exec`, so nothing leaks. |
| `getrandom(buf, len, 0)` | `core/random.c` | `getentropy()` in chunks of at most 256 bytes | none. It reads the kernel CSPRNG, fills the whole buffer or fails with errno, and `random.c` keeps its `/dev/urandom` fallback. |
| `memrchr` | `integrations/http.c` (host:port split) | portable inline loop | none |

These need no shim:

- `pipe2`, `dup3` and `MSG_NOSIGNAL` exist in the macOS 27 SDK.
- `sched_getaffinity` (`config.c`) is already behind `#ifdef __linux__`.
- `SYS_close_range` (`storage/process.c`) is behind `#if defined(SYS_close_range)`, so the port's own close loop runs instead.

## What epoll-shim covers

epoll-shim provides `sys/epoll.h` and `sys/eventfd.h` for the three files that include them
(`http/loop.c`, `http/request.c`, `cable/socket.c`).

In those files, its headers redirect `close`, `fcntl`, `read`, `write` and `poll` to
`epoll_shim_*` wrappers. Each wrapper looks up its fd in the shim's table before forwarding. Socket
I/O goes through `recv`/`send`/`sendmsg`, which are not redirected. Only the eventfd wake-ups and the
listener `fcntl` pay for the lookup.

`EPOLLRDHUP` maps to kqueue `EV_EOF`, and level-triggered `EPOLLIN`/`EPOLLOUT` map to `EVFILT_READ`/`EVFILT_WRITE`. Every
`epoll_ctl` is one `kevent()` call. On Linux it would be one `epoll_ctl` syscall, so the syscall count is
the same, but the shim keeps its own bookkeeping under a mutex.

A 3-second `sample` was taken under 16-connection load:

- No epoll-shim function appeared among the top-of-stack entries. Each had fewer than 5 of more than
  20k samples.
- `kevent` itself, which covers both `epoll_wait` blocking and the `ctl` calls, had 901 samples.
- The mutex waits that showed up were mostly SQLite's (`unixShmLock`, `sqlite3Malloc`), not the
  shim's.

One more difference outside the request path: `close_range` is absent, so a forked media child
closes fds one at a time, up to `sysconf(_SC_OPEN_MAX)` (capped at 2^20).

## Other macOS differences (flags, not source)

- **Dead stripping.** GNU ld's `-Wl,--gc-sections` is replaced by ld64's `-Wl,-dead_strip`. To do
  this, `MODE_LDFLAGS` is overridden on the command line, which also drops the Makefile's `+=`.
- **Undefined weak symbols.** Three test seams are declared `__attribute__((weak))` and are never
  defined in production: `cf_users_push_resolve_host`, `cf_users_push_test_resolve_host` and
  `cf_users_push_test_exchange`. ELF resolves them to NULL. ld64 needs `-Wl,-U,_name` for each, and
  then they are weak imports that dyld binds to NULL, which matches Linux.
- **Frameworks for libcurl.** libcurl on macOS calls `SCDynamicStoreCopyProxies` and `CFRelease`
  once at init (`Curl_macos_init`, a getaddrinfo workaround). The app link therefore adds
  `-framework CoreFoundation -framework SystemConfiguration`.
  - The recorded `vendor/probes/scripts/curl-clang.sh` probe link lacks these frameworks, so
    `make deps-build` builds and installs libcurl and then fails at the curl probe, which is the last
    step.
  - The probe passes when you relink it by hand with the two frameworks (see below).
- **`sprintf` deprecation.** The macOS SDK marks `sprintf` as deprecated, and `integrations/http.c`
  and `integrations/webhook.c` call it. Because the build uses `-Werror`, `-Wno-deprecated-declarations`
  is added. The behaviour of the calls is unchanged.
- **Media tools.** `CF_PROC_*_PATH` keep their compiled-in Linux defaults (`/usr/bin/vips`,
  `/usr/bin/ffmpeg`, `/usr/local/bin/cf-vips`), which are absent here. Image variants and video
  previews therefore fail, as they would on a Linux host without the pinned media tools. The
  benchmark and the browser gate don't need them.
- **Event loops.** On macOS, `CF_LOOPS` defaults to 1 because there is no affinity. `apps/c.sh`
  sets it to `min(BENCH_CPUS, 4)` = 4, which matches the 4-CPU cpuset the container ran under.

## Build

Run the build from a symlink whose path has no spaces, because autotools rejects spaces. Here that is
`scratchpad/cfc -> bench/campfire-ports/c` and `scratchpad/cmac -> bench/campfire/c-macos`.

```sh
brew install epoll-shim                       # 1 formula, no dependencies
cd "$CFC"                                     # space-free path to the clone
for s in vendor/scripts/*.sh; do              # = make deps, minus filc.sh
  case $s in */filc.sh) continue;; esac       # (Linux x86_64 Fil-C + sudo mount; not used by MODE=bench)
  bash "$s"
done
env -u CPPFLAGS -u LDFLAGS make deps-build    # stops at the curl probe link (see above); then:
O=vendor/build/openssl-clang/install C=vendor/build/curl-clang
clang -std=c11 -D_POSIX_C_SOURCE=200809L -D_GNU_SOURCE -Wall -Wextra -Werror -pthread \
  -I$C/install/include -o $C/probe/curl_probe_clang vendor/probes/src/curl/curl_probe.c \
  $C/install/lib/libcurl.a $O/lib/libssl.a $O/lib/libcrypto.a -lz -ldl -pthread \
  -framework CoreFoundation -framework SystemConfiguration
vendor/probes/src/curl/http_server.sh vendor/probes/src/curl/www $C/probe/curl_probe_clang \
  "http://127.0.0.1:@PORT@/probe.txt" campfire-f00-curl-probe-body   # CURL_PROBE: ALL CHECKS PASSED

EP=/opt/homebrew/opt/epoll-shim
env -u CPPFLAGS -u LDFLAGS -u CFLAGS -u APP_VERSION -u GIT_REVISION make -j8 bench \
  MODE_CFLAGS="-O3 -flto -I$EP/include/libepoll-shim -include $CMAC/macos_compat.h -Wno-deprecated-declarations" \
  MODE_LDFLAGS="-flto -Wl,-dead_strip -Wl,-U,_cf_users_push_resolve_host -Wl,-U,_cf_users_push_test_resolve_host -Wl,-U,_cf_users_push_test_exchange -L$EP/lib -lepoll-shim -framework CoreFoundation -framework SystemConfiguration"
# -> build/bench/campfire
```

- **`APP_VERSION` and `GIT_REVISION`.** These are unset so that the binary carries the Makefile
  default, `0.1.0`. Otherwise the seed's `reference.env` value (`parity`) would be baked in.
- **`CPPFLAGS` and `LDFLAGS`.** The shared shell profile exports these (pointing at Homebrew Ruby),
  and autotools picks them up. In this run they leaked into the libxcrypt and curl configure steps.
  Those directories hold only Ruby files, so nothing changed, but unset them anyway.

**Results** (8-core M2, load average 15–30 from other agents):

- `make deps` (git fetches): 150 s.
- `make deps-build`: 300 s (vendor/build is 1.1 GB).
- Clean `make bench`: 20 s, compiled with `-Werror` and no warnings.
- Binary: 8,384,680 bytes. It links dynamically against `libepoll-shim.0.dylib`, CoreFoundation,
  SystemConfiguration and libSystem. All vendored libraries are static.

**Gate.** `node browser/smoke.mjs` on a fresh, empty `DATA_DIR` passed 3 of 3 runs. `/up` and
`/first_run` returned 200.

On the seeded copy:

- Login with `loadgen` worked.
- The room page returned 200.
- A 5-second, 16-connection `loadgen http` run on the busiest room returned only 200s, with 0 errors.
