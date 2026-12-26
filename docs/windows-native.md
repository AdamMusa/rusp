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
after: the same size and the same sha256 on macOS and on Linux.

## Where it stands

Spinel already has a native Windows port (`lib/win32/` and `win32.mk` in
Spinel, community-maintained): MinGW-w64 gcc against the UCRT, as MSYS2
and RubyInstaller's Devkit ship it, with a POSIX layer over Win32 that
gives the runtime file descriptors for sockets, `poll`, `mmap`, signals
delivered on the console's Ctrl-C, Ctrl-Break and close, `posix_spawn`
over `CreateProcessW`, threads, and `fork` answering `ENOSYS`. On a
`windows-latest` runner, in an MSYS2 UCRT64 shell, at Spinel's pin:

| step | result |
|---|---|
| Spinel (`make deps && make`): `spinel.exe` and its runtimes | builds |
| a small program: strings, a `Thread`, a `TCPServer` and a client | builds and runs |
| Fluxpinel (`make fluxpinel`), the interpreter `rusp server` reloads with | fails: `tools/fetch_libs.rb` runs `tar -xf D:/...`, which MSYS2's tar reads as an archive on a remote host named `D`. Fixed on the fork's `windows` branch (tar runs in the temporary directory, on relative names), for a pull request upstream; then: CENSUS_FLUX |
| Rusp's hello (`examples/hello/app.rb`) | Spinel generates its C (4.4 MB); gcc stops at the first header Windows lacks, `<sys/random.h>`. The whole census is below |
| the `rusp` command (`cli/build.sh`) | compiling Rusp's SQLite failed: `vendor/sqlite/build.sh` named its scratch path `TMP`, which MSYS2 exports, so gcc looked for its temporary directory there. Fixed in this branch (the variable is `PART`); then: CENSUS_CLI |
| the `rusp` launcher on a Windows Ruby | says that Rusp runs under WSL2, and how to set that up |

### The census

CENSUS_TABLE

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

### Step 1: one process, built natively (5 to 8 days)

A Windows build that serves in one process: `rusp build` writes
`bin\myapp.exe`, and the executable runs as `RUSP_WORKERS=0` does on
POSIX, with `RUSP_THREADS` event loops on Spinel's threads
(`rusp/server/threads`, compiled in on Windows) for the cores. No
supervisor, no fork, no elastic board.

1. **Integers that are 64 bits on Windows too** (2 days, most of it
   mechanical). Spinel gains an FFI spec for a pointer-sized integer
   (`:intptr`, C `intptr_t`), a pull request upstream; Rusp's `ffi_func`
   specs move from `:long` to it, and its C from `long` to `intptr_t`,
   one word for another on the same line, so no Ruby line moves (line
   numbers are in every backtrace, and so in the binary). On macOS and
   Linux `intptr_t` is `long`, the same type: the hello app's size and
   sha256 must not change, and that is the step's check.
2. **The poller on Windows** (1 day). A `sys/epoll.h` of Rusp's own,
   reached only by the include path `rusp build` adds on Windows, gives
   `epoll_create1`, `epoll_ctl` and `epoll_wait` over Spinel's `poll`:
   `server/native.rb` compiles its epoll branch unchanged. (Step 3
   replaces it with a scalable one.)
3. **The headers Windows lacks** (half a day). `<sys/random.h>`'s
   `getrandom` over `getentropy`, in Spinel's `lib/win32` (a pull
   request), and the rest of the census's missing names, each behind
   `#ifdef _WIN32` inside C that POSIX compiles to the same code, or in
   Rusp's Windows headers.
4. **Serving in one process** (1 day). `rusp build` on Windows passes
   `-D RUSP_WINDOWS=true`; under it the default worker count is 0, the
   elastic board and the supervisor's process children are left out at
   compile time, `SIGHUP` stops instead of re-executing, and a
   `Rusp.supervise` child or a `RUSP_WORKERS` above 0 is refused at boot
   with a message. The constant is read only in code that a POSIX build
   folds away; a statement that names it goes at the end of a file, so no
   line of a POSIX build moves.
5. **The `rusp` command and `rusp server`** (2 days). Fluxpinel on
   Windows (the fork's `windows` branch, then whatever its build needs
   next), SQLite as a `.dll` for the interpreter (`build.sh shared`), the
   dev server restarting its child instead of sending it `SIGHUP`, and
   the commands' shell steps (`spinel_install.sh`, `build.sh`) run under
   the MSYS2 or Devkit `sh` that Spinel's Windows build already needs.
6. **CI** (half a day): the `native` job builds the hello app, serves it
   and fetches `/`, `/json` and `/users/1`, and runs `rusp new`, a
   scaffold, `rusp build` and the app with the rusp command it built.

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
  name: the same structures, the same atomics, mapped where each process
  chooses, so they keep offsets, not pointers (which they already do,
  being mapped before fork at one address today: to check).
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
| 1 | `rusp server`, `rusp build` and a one-process `.exe` on Windows | 5 to 8 |
| 2 | `gem install rusp` and `rusp check --fix` on Windows, prebuilt | 2 to 3 |
| 3 | thousands of connections per process (wepoll) | 3 to 5 |
| 4 | worker processes, supervision, elastic workers, reloads | 6 to 10 |
| 5 | console events and a Windows service | 2 |

About four weeks for all five, the first usable result after one to two.
Spinel's side (the FFI spec, `<sys/random.h>`, Fluxpinel's build) is a few
small pull requests to its Windows layer, each on the fork's `windows`
branch first.
