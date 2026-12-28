# Native Windows

Rusp 0.1.0.alpha1 runs on Windows under WSL2 ([Windows](installation.md#windows)).
This page is the plan for running it on Windows itself: `rusp server` and
`rusp build` in PowerShell, and a built app that is a Windows `.exe`. It
starts from what CI measures today (`.github/workflows/windows.yml`, the
`native` job), lists what Rusp takes from POSIX and what Windows has in its
place, and orders the work so that the first step already gives something
usable.

Every step keeps macOS and Linux exactly as they are: Windows code is
chosen at compile time (`#ifdef _WIN32` in C that only Windows compiles, a
`-D RUSP_WINDOWS=true` that only `rusp build` on Windows passes, files
that only a Windows build requires), and each step that touches a file a
POSIX build compiles is checked by building `examples/hello` before and
after: the same size and the same sha256 on macOS and on Linux. (Both
builds in one directory and to one file name: the source paths are in the
binary, and on macOS so is the output's name, in its code signature.)

## Where it stands

Spinel already has a native Windows port (`lib/win32/` and `win32.mk` in
Spinel, community-maintained): MinGW-w64 gcc against the UCRT, as MSYS2
and RubyInstaller's Devkit ship it, with a POSIX layer over Win32 that
gives the runtime file descriptors for sockets, `poll`, `mmap`, signals
delivered on the console's Ctrl-C, Ctrl-Break and close, `posix_spawn`
over `CreateProcessW`, threads, and `fork` answering `ENOSYS`.

On a `windows-latest` runner, in an MSYS2 UCRT64 shell (the `native` job
of `.github/workflows/windows.yml`), at Spinel's pin with the fork's
`windows` branch on top:

| step | result |
|---|---|
| Spinel (`make deps && make`) | builds, and a small program (strings, a `Thread`, a `TCPServer` and a client) runs |
| Fluxpinel (`make fluxpinel`), the interpreter of `rusp server` | fails. Three things in a row: `tools/fetch_libs.rb` ran `tar -xf D:/...`, which MSYS2's tar takes for an archive on a host named `D` (fixed on the fork's `windows` branch: tar runs on relative names); it needs `patch` (an MSYS2 package to install); then Fluxpinel's own compile does not put Spinel's `lib/win32` on the include path, and `spinel_rt.h` stops at `<pwd.h>` |
| Rusp's hello, its C | Spinel generates it (4.4 MB). Against Spinel's headers alone gcc reports 45 errors in four files (below); with `lib/rusp/win32` ahead of them, none, and it links |
| the `rusp` command (`cli/build.sh`) | builds, once two things are fixed (both in this branch): `vendor/sqlite/build.sh` named its scratch path `TMP`, which MSYS2 exports, so gcc looked for its temporary directory there; and the command needs `lib/rusp/win32` like any program |
| `rusp build examples/hello/app.rb` with that command | builds `hello.exe` (9.2 MB, 44 s) |
| `hello.exe` with `RUSP_WORKERS=0` | boots, logs `listening on http://127.0.0.1:3997`, accepts the first connection, and fails on it: `FrozenError: can't modify frozen String: ""`. This is the 32-bit `long` (below): `rusp_head_scan` packs the request line's offsets into a `long` at bits 20, 40 and 60, and gcc warns `left shift count >= width of type` at each such place (14 in hello's C) |
| `rusp new`, a scaffold, `rusp db:migrate` with that command | `rusp new` and the scaffold work. `db:migrate` builds its binary, and Spinel writes `build/demo-dev.exe`; the command looks for `build/demo-dev`, finds nothing and says `compilation failed`. (Before that, Spinel did not resolve a `require_relative` of a drive-absolute path, `D:/...`, which every `build/main.rb` uses on Windows: fixed on the fork's `windows` branch) |
| the `rusp` launcher on a Windows Ruby | says that Rusp runs under WSL2, and how to set that up |

### What Spinel's headers lack

The census of the job: gcc on hello's C with Spinel's Windows headers, each
missing header replaced by an empty one until every other error shows.

| file | what Windows lacks | errors | in `lib/rusp/win32` |
|---|---|---|---|
| `server/native.rb` | `<sys/epoll.h>`: `epoll_create1`, `epoll_ctl`, `epoll_wait`, `EPOLL*` | 17 | `sys/epoll.h`: the same calls over `poll` |
| `server/elastic.rb` | `struct cmsghdr`, `CMSG_*`, `SCM_RIGHTS`; `CLOCK_MONOTONIC_RAW` | 24 | `sys/socket.h`, `time.h` (names only: one process hands no descriptor over) |
| `crypto/secure_random.rb`, `security/rate_limit.rb` | `<sys/random.h>`: `getrandom` | 1 | `sys/random.h`: over `getentropy` (`BCryptGenRandom`) |
| `telemetry/native.rb` | `<sys/utsname.h>`: `uname`; `getloadavg` | 3 | `sys/utsname.h`, `stdlib.h` |

The rusp command's C has the epoll and `getrandom` errors only. The
generic ones (`getrandom`, `uname`, `getloadavg`, `CLOCK_MONOTONIC_RAW`,
the `CMSG` names) belong in Spinel's Windows layer, as pull requests; the
epoll calls are Rusp's own need and stay in `lib/rusp/win32`.

`rusp build` (and `cli/build.sh`) put `lib/rusp/win32` first on the C
include path only on Windows (`windows_host?` in `cli/rusp.rb`, which is
false in every macOS and Linux build of the command): a POSIX build never
reads it. `examples/hello` built from `main` and from this branch is the
same file on macOS and on Linux (the `toolchain` job compares them).

## What Rusp takes from POSIX

Rusp's C is the `ffi_source` blocks of 26 files in `lib/rusp/` (sockets,
the poller, signals, shared memory, the supervisor, crypto, SQLite's
glue). What each needs on Windows:

| what | where | on POSIX | on Windows |
|---|---|---|---|
| integers across FFI | every `ffi_func` (348 of 355 use `:long`) | `long` is 64 bits (LP64) | `long` is 32 bits (LLP64): pointers (the shared boards, the rate-limit table), millisecond clocks and byte counts are cut to 32 bits |
| the event loop | `server/native.rb`: `rusp_poller`, `rusp_watch`, `rusp_wait`, `rusp_accept_batch` | kqueue (macOS), epoll (Linux) | none of either; Spinel's layer has `poll` (WSAPoll); wepoll gives epoll's interface over AFD polling, and IOCP is the native model |
| workers | `lib/rusp.rb`, `server/supervision.rb` | `fork` of the booted master: copy-on-write, nothing to boot again | no `fork`: a worker is a new process of the same executable, which boots the app itself; or threads in one process (`rusp/server/threads`, which Spinel's M:N threads already run) |
| the listening socket in workers | inherited across `fork`; `RUSP_LISTEN_FD` across a reload's `exec` | inherited descriptor | `WSADuplicateSocket` into the new process (the `WSAPROTOCOL_INFOW` blob over a pipe), then `WSASocket` there |
| moving keep-alive connections between workers | `server/elastic.rb`: `SCM_RIGHTS` over a Unix socket | `sendmsg` with a descriptor | `WSADuplicateSocket` with the target's pid; or off: one process has nothing to move |
| shared boards | elastic, supervision, rate limits, telemetry, cable, sqlite glue: `mmap(MAP_SHARED \| MAP_ANON)` before `fork` | anonymous shared mapping inherited by children | a named file mapping (`CreateFileMappingW` on the paging file, `Local\rusp-<pid>-<board>`) that each worker opens by name; in one process, plain memory |
| the supervisor | `server/supervision.rb`: `SIGCHLD` through a wake pipe, `waitpid`, `kill(SIGTERM)` then `SIGKILL` | signals and process groups | a job object (children die with the master: `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`), `WaitForMultipleObjects` on process handles or a completion port bound to the job, a named event per child for a graceful stop, `TerminateProcess` for a forced one |
| signals | `server/native.rb`: `SIGTERM`, `SIGINT` stop, `SIGHUP` reloads, `SIGPIPE` ignored | `sigaction` | Spinel maps the console's Ctrl-C to `SIGINT`, Ctrl-Break to `SIGBREAK`, closing the window to `SIGHUP`; a service stop is `SERVICE_CONTROL_STOP`; no `SIGPIPE` (a closed peer is `EPIPE`) |
| a reload (zero-downtime deploy) | `server/server.rb`: `exec` of the new binary with the listener inherited | `exec` replaces the process | no `exec` that keeps the pid: the master starts the new executable, hands it the listener (`WSADuplicateSocket`) and drains |
| randomness | `crypto/secure_random.rb`, `security/rate_limit.rb` | `arc4random_buf`, `getrandom` | `BCryptGenRandom` (Spinel's layer has `getentropy` over it) |
| memory and CPU readings | `server/memory.rb`, `telemetry/native.rb`, `supervision.rb` | `/proc`, `mach_*`, `getrusage` | `GetProcessMemoryInfo`, `GetProcessTimes` (Spinel's `getrusage` reads them) |
| the dev server's reload | `cli/rusp.rb`: `Process.kill("HUP", pid)` to the interpreter | the app re-execs itself | `Process.kill` ends a child on Windows: stop it and start a new one on the same port |
| SQLite for `rusp server` | `vendor/sqlite/build.sh shared` | `.so`, `.dylib` | a `.dll` |

## The plan

Each step ends with something a person can use, and adds a CI job that
keeps it working. Estimates are working days for one person who knows
Rusp's server and Spinel's Windows layer.

### Step 1: one process, built natively (4 to 6 days left)

A Windows build that serves in one process: `rusp build` writes
`bin\myapp.exe`, and the executable runs as `RUSP_WORKERS=0` does on
POSIX, with `RUSP_THREADS` event loops on Spinel's threads
(`rusp/server/threads`) for the cores. No supervisor, no fork, no elastic
board.

Done in this branch: the headers (`lib/rusp/win32`, above), the poller (its
`sys/epoll.h`, which `server/native.rb`'s epoll branch compiles against
unchanged), the rusp command building natively, and `rusp build app.rb`
writing an executable that boots and listens. Left:

1. **Integers that are 64 bits on Windows too** (2 days, most of it
   mechanical; what the first request trips on). Spinel gains an FFI spec
   for a pointer-sized integer (`:intptr`, C `intptr_t`), a pull request
   upstream; Rusp's `ffi_func` specs move from `:long` to it (348 of 355),
   and its C from `long` to `intptr_t` (about 2,600 words), one word for
   another on the same line, so no Ruby line moves (line numbers are in
   every backtrace, and so in the binary). On macOS and Linux `intptr_t` is
   `long`, the same type: hello's size and sha256 must not change, and that
   is the step's check, on both, as the `toolchain` job does now.
2. **Executables are `.exe`** (half a day). Spinel writes `out.exe` for
   `-o out`; the rusp command looks for, renames, sizes and starts
   `build/<app>-dev`, `bin/<app>` and `bin/<app>-tasks` by their POSIX
   names. One helper in `cli/rusp.rb` names them, `.exe` on Windows.
3. **Serving in one process** (1 day). `rusp build` on Windows passes
   `-D RUSP_WINDOWS=true`; under it the default worker count is 0, the
   elastic board and the supervisor's process children are left out at
   compile time, `SIGHUP` stops instead of re-executing, and a
   `Rusp.supervise` child or a `RUSP_WORKERS` above 0 is refused at boot
   with a message. The constant is read only in code a POSIX build folds
   away, and a statement that names it goes at the end of a file, so no
   line of a POSIX build moves.
4. **`rusp server`** (1 to 2 days). Fluxpinel on Windows: its compile
   needs Spinel's `lib/win32` flags (`win32.mk`'s `PLATFORM_FLAGS`), then
   whatever comes next (it links with `-rdynamic` and loads the
   `ffi_source` objects it compiles with `dlopen`, both of which have
   Windows equivalents in Spinel's layer); SQLite as a `.dll` for it
   (`build.sh shared`); and the dev server restarting its child instead of
   sending it `SIGHUP` (on Windows `Process.kill` ends a child).
5. **CI** (half a day): the `native` job's steps become checks (no
   `continue-on-error`): hello serves `/`, `/json` and `/users/1`, and a
   scaffolded app builds and serves `/posts`.

Spinel's side, each first on the fork's `windows` branch, then a pull
request upstream: the two fixes there now (Fluxpinel's `fetch_libs.rb`,
`require_relative` of a drive-absolute path), the `:intptr` spec,
Fluxpinel's Windows flags, and the generic headers.

### Step 2: a windows-x86_64 release (2 to 3 days)

- `release.yml` gains `{ os: windows-latest, platform: windows-x86_64 }`
  in the assets matrix, built in MSYS2 UCRT64: `spinel.exe` with Fluxpinel
  and its runtime, the `rusp.exe` command, SQLite's archive and DLL.
- `RuspInstaller.platform` answers `windows-x86_64` for a Windows Ruby
  (`x64-mingw-ucrt`), and the launcher's WSL2 message goes away for it.
- The C compiler: Spinel needs MinGW-w64 gcc on the UCRT. RubyInstaller
  with its Devkit (`ridk install`) has it, and Spinel already finds it
  there; `rusp check --fix` says `ridk install` when it is missing (MSYS2:
  `pacman -S mingw-w64-ucrt-x86_64-gcc`).
- `install_test.sh` runs on the Windows runner in the MSYS2 shell, as on
  the others, as part of the release.

### Step 3: a scalable event loop (3 to 5 days)

`poll` walks every descriptor on each wait: enough for development and a
small site, not for 10,000 connections. Two ways, behind the same four
functions of `server/native.rb`:

- **wepoll** (2 days): epoll's interface over the AFD driver's polling,
  the readiness model the event loop is written for, a single C file
  (BSD-2) used by libzmq and others. It takes `SOCKET` handles; Spinel's
  descriptors give theirs with `_get_osfhandle`. Level-triggered, as
  Rusp's epoll use is, and `EPOLLONESHOT` where the shared listener needs
  `EPOLLEXCLUSIVE`.
- **IOCP** (2 to 3 weeks): completion instead of readiness. Reads and
  writes become overlapped operations with buffers the kernel owns until
  they complete, which reaches into the event loop's buffering; the most
  throughput on Windows, and a second design to maintain. Not before
  wepoll has been measured and found short.

### Step 4: worker processes (6 to 10 days)

The same supervision as on POSIX, with processes started instead of
forked:

- **Workers** are `bin\myapp.exe` started again with a worker role
  (`RUSP_WORKER=<index>`, the board's name and the master's pid in the
  environment). Each boots the app itself: start-up per worker is the
  app's boot time, and memory is not shared copy-on-write, so the default
  is fewer workers than cores.
- **The listener** is duplicated into each worker with
  `WSADuplicateSocket(listener, worker_pid, &info)`; the 372-byte
  `WSAPROTOCOL_INFOW` goes down an anonymous pipe the worker inherits, and
  the worker makes it a socket with `WSASocketW(..., &info, ...)`. Every
  worker accepts on it (Windows has no `SO_REUSEPORT`; one listener
  shared by several processes is its model).
- **The boards** (supervision, elastic, rate limits, telemetry, cable)
  are named file mappings the master creates and each worker opens by
  name: the same structures and atomics, mapped where each process
  chooses, so a board must hold offsets, not pointers into itself (each
  board to be checked: mapped before fork today, it sits at one address
  in every worker).
- **Elastic**'s connection hand-over duplicates the socket into the
  target worker (`WSADuplicateSocket` with its pid) and sends the info
  blob through its inbox pipe instead of `SCM_RIGHTS`.
- **The supervisor**: the master puts its children in a job object
  (`JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`: none outlives it), learns of an
  exit from the job's completion port (`JOB_OBJECT_MSG_EXIT_PROCESS`, the
  `SIGCHLD` of Windows, which also wakes its loop), asks a child to stop
  with a named event the child waits on beside its sockets, and ends it
  with `TerminateProcess` at the shutdown deadline. Exit codes stand in
  for `WIFSIGNALED`.
- **A reload** (zero-downtime deploy) starts the new executable as a new
  master generation, hands it the listener the same way, and drains the
  old one when the new one reports ready on its board.

### Step 5: signals and services (2 days)

| POSIX | Windows |
|---|---|
| `SIGINT` (Ctrl-C) | `CTRL_C_EVENT`, which Spinel delivers as `SIGINT`: a graceful stop |
| `SIGTERM` | `CTRL_BREAK_EVENT` (`SIGBREAK`) sent with `GenerateConsoleCtrlEvent` to a child started in its own process group, and `CTRL_CLOSE_EVENT`, `CTRL_SHUTDOWN_EVENT`: a graceful stop |
| `SIGHUP` (reload) | a named event `Local\rusp-<pid>-reload`, set by `bin\myapp.exe reload <pid>` |
| `SIGKILL` | `TerminateProcess` |
| `SIGCHLD` | the job object's completion port |
| `SIGPIPE` | none: a write to a closed peer is `EPIPE` |
| a service manager (systemd) | a Windows service: `bin\myapp.exe service install` registering it with the service control manager, `SERVICE_CONTROL_STOP` as the graceful stop |

### Summary

| step | gives | days |
|---|---|---|
| 1 | `rusp server`, `rusp build` and a one-process `.exe` on Windows | 4 to 6 left |
| 2 | `gem install rusp` and `rusp check --fix` on Windows, prebuilt | 2 to 3 |
| 3 | thousands of connections per process (wepoll) | 3 to 5 |
| 4 | worker processes, supervision, elastic workers, reloads | 6 to 10 |
| 5 | console events and a Windows service | 2 |

About four weeks for all five, the first usable result (step 1) after one.
