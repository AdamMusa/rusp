# Windows

Rusp's target for 0.1.0.alpha4 is native Windows: `gem install rusp --pre`
with a Windows Ruby (RubyInstaller with its Devkit, or MSYS2's UCRT64
Ruby), a prebuilt `windows-x86_64` toolchain, and `rusp new`, `rusp build`,
`rusp server` and the built `bin\myapp.exe` working in PowerShell or an
MSYS2 shell. This page is where that stands, what Rusp takes from POSIX
and what replaces it on Windows, and the design of the Windows code. Until
it lands, Windows runs Rusp under WSL2 with the Linux toolchain
([Windows under WSL2](installation.md#windows)).

CI: `.github/workflows/windows.yml`, the `native` job (a `windows-latest`
runner, MSYS2 UCRT64: MinGW-w64 gcc against the UCRT).

## Where it stands

| what | native Windows |
|---|---|
| Spinel (`make deps && make`) | builds (Spinel's own Windows port: `lib/win32`, `win32.mk`) |
| Fluxpinel, the interpreter of `rusp server` | builds and runs `rusp server`, `rusp console` (IRB, with Spinel's `ffi` package for prism) and the `db:` commands, from the unpacked release asset (linked statically; a program's `ffi_source` C compiled to DLLs that link against the interpreter's import library, the DLLs `ffi_lib` opened and the earlier `ffi_source` DLLs); without it the development commands run a compiled development build (below) |
| the `rusp` command | plain Ruby, run by the Windows Ruby (the gem's launcher; `cli/build.sh` writes `bin/rusp` in a clone); what it writes it writes with LF line ends, as everywhere |
| `rusp build`, an app's `.exe` | builds (`bin\myapp.exe`, `build\myapp-dev.exe`) |
| serving | one process, its event loops on threads, under a supervisor that restarts it (below). examples/hello serves `/`, `/json`, `/users/7` and a burst of 50 connections |
| the framework's unit tests (`test/unit_framework_test.rb`), the C coroutine engine (`test/coroutine_feature_test.rb`) | pass (250; 10) |
| requests a second, hello, a 4-core runner (for information) | 37.9k with one event loop, 39.7k by default, against 46.3k and 46.6k on the Linux runner, from a Ruby client on the same machine (`windows.yml`, input `bench`) |
| worker processes, elastic workers, zero-downtime reload | not yet (the design is below) |
| `windows-x86_64` release assets | `script/release_windows.sh` (Spinel with Fluxpinel, and SQLite; checked to load only Windows' own DLLs); `windows.yml` runs the release's install test on them |

`rusp server` on Fluxpinel works as on POSIX, except that the app
serves as one process (its event loops on threads), a reload restarts
the interpreter (Windows has no `SIGHUP` to send it), and Rusp's SQLite
DLL is found through `PATH`. Without Fluxpinel (Windows
only): the app is compiled as a
development build (`rusp build --dev`, incremental) and run; a saved
change rebuilds it and the new binary replaces the running one, and a
change that does not build leaves the previous one serving. `rusp
db:migrate` and the other commands that run the app use the same build.
Slower per change than the interpreter, the same app.

### Notes

- Fluxpinel compiles Rusp's C into DLLs that link against the
  interpreter's import library and the DLLs `ffi_lib` opened. A DLL keeps
  the name it was linked under and a DLL linked against it imports that
  name, so `vendor/sqlite/build.sh` links the SQLite DLL under its final
  name. MinGW's gcc links those DLLs against `libwinpthread-1.dll`, which
  MSYS2's `ucrt64/bin` (on `PATH` in its shell, and RubyInstaller's
  Devkit's) provides.
- `getifaddrs` answers no interfaces (`lib/rusp/win32/ifaddrs.h`): a
  database host is this machine when it is `localhost` or a loopback
  address.
- The app's `bin/rusp`, `bin/dev` and `bin/setup` are `sh` scripts: in
  PowerShell, run `rusp` (the gem's command) in their place.

### The server process and its supervisor

Without `fork`, a production binary on Windows (`bin\myapp.exe`, with
`RUSP_WORKERS` unset or above 0) is a supervisor
(`lib/rusp/server/windows.rb`, loaded only by a Windows build): it starts
the same program again as the server (`RUSP_WORKERS=0`, its own command
line, in its own process group and in a job object that ends it if the
supervisor ends), and when the server exits abnormally restarts it with
the POSIX supervisor's rule: at once, backing off from 100 ms to 5 s while
it keeps dying within a second of starting, at most `RUSP_MAX_RESTARTS`
restarts within `RUSP_MAX_RESTARTS_WITHIN_S`, then `RUSP_GROUP_COOLDOWN_S`
down before it is tried again. Ctrl-C, Ctrl-Break and closing the console
reach the supervisor, which passes them on as Ctrl-Break, the server's
graceful stop (in-flight requests get `RUSP_SHUTDOWN_GRACE_MS`), and ends
it if it has not stopped 2 s after that. `RUSP_WORKERS` above 0 becomes
the server's event loops (`RUSP_THREADS`) unless those are set.
`RUSP_WORKERS=0` serves in the started process, unsupervised, as on POSIX.
On Windows `SIGHUP` (the console's close) and `SIGBREAK` stop the server;
there is no reload.

### Spinel and Fluxpinel on Windows

Spinel has a native Windows port, community-maintained: MinGW-w64 gcc
against the UCRT, as MSYS2 and RubyInstaller's Devkit ship it
(`win32.mk`, included when `$(OS)` is `Windows_NT`), with a POSIX layer
over Win32 in `lib/win32/`: file descriptors for sockets, `poll` over
`WSAPoll`, `mmap` over file mappings, signals delivered on the console's
Ctrl-C, Ctrl-Break and close, `posix_spawn` over `CreateProcessW`, threads
over winpthreads, a coroutine context switch for the Windows x64 ABI that
moves the TEB's stack bounds with the registers (`sp_win32_ctx.c`), and
`fork` answering `ENOSYS`. Programs link statically: a built `.exe` needs
no MinGW DLL beside it.

Rusp's Windows changes to Spinel live on the fork: branch
`rusp-0.1-windows` (on top of `rusp-0.1-portable`, the alpha3 line),
`rusp-0.1-windows-flux` (Fluxpinel), and `rusp-0.1-console-windows`, all
of it on top of `rusp-0.1-console`, which `SPINEL_VERSION` pins:

- Fluxpinel's `tools/fetch_libs.rb` runs `tar` on relative names (MSYS2's
  tar took a Windows Ruby's `D:/...` path for a remote archive).
- A `require` of a drive-absolute path (`C:/...`) names that file; it was
  joined to the requiring file's directory.
- FFI: `:long` and `:ulong` are the word on Windows too. Spinel's Integer
  is `intptr_t`, and its FFI documents `long` as "as wide as the word";
  under Windows' LLP64 model C's `long` is 32 bits beside a 64-bit word,
  so `:long` crosses as `long long` there (and Fluxpinel passes `long` and
  `size_t` as wide as `intptr_t` and `size_t`). macOS and Linux compile
  exactly as before.
- Fluxpinel builds on Windows: Spinel's Windows flags, `-lffi
  -Wl,--export-all-symbols` for `-ldl -rdynamic`, linked statically, a
  program's `ffi_source` compiled to a DLL, drive paths absolute, lists
  separated by `;`.
- A `--debug` build exports its symbols, where MinGW's gcc has no
  `-rdynamic`.

### Integers: Rusp's C is `intptr_t`

Every `ffi_func` of Rusp passes integers as `:long` (1,134 of them), and
its C carried them as `long`: pointers held as integers (shared boards,
the rate-limit table, buffers), millisecond clocks, byte counts. Windows
cut each of those to 32 bits; the first request already failed on it
(`rusp_head_scan` packs the request line's offsets at bits 20, 40 and 60).
Rusp's C now says `intptr_t` where it said `long` (`uintptr_t` for
`unsigned long`, `strtoll` for `strtol`, `PRIdPTR` and `SCNdPTR` in
formats), which is `long` on macOS and Linux: the same types, the same
machine code.

## What Rusp takes from POSIX

Rusp's C is the `ffi_source` blocks of 29 files in `lib/rusp/` and
`cli/`. By area, with what each becomes on Windows (Spinel's layer where
it already answers, Rusp's `lib/rusp/win32/` headers otherwise):

### Process model

| POSIX | where | Windows |
|---|---|---|
| `fork` of the booted master into workers (copy-on-write) | `lib/rusp.rb` (`Rusp.run`), `server/supervision.rb` (`rusp_sv_fork`) | no `fork`. Step 1: one process (`RUSP_WORKERS=0`), with `RUSP_THREADS` event loops on Spinel's threads for the cores. Step 2: workers are the same `.exe` started again with a role (below) |
| `fork` in a test or a child task | `record/adapters/sqlite.rb`, `security/rate_limit.rb`, `controller/web.rb`, `cable/cable.rb`, `telemetry/native.rb`, `integrations/redis/redis.rb`, `cli/rusp.rb` | Spinel's `fork` answers `ENOSYS`: the one-process server never reaches these; each is to be checked on Windows as its feature is (a forked SQLite setup child, the job runner's process) |
| `waitpid`, `WIFEXITED`, `WIFSIGNALED` | `server/supervision.rb` | process handles: `WaitForMultipleObjects`, or the job object's completion port; the exit code stands in for the signal |
| `execv` of the new binary (zero-downtime reload) | `server/supervision.rb` | no `exec` that keeps the pid: the master starts the new `.exe`, hands it the listener, drains |
| `setsid`, process groups | `server/supervision.rb` | a job object with `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`: no child outlives the master |

### Event loop

| POSIX | where | Windows |
|---|---|---|
| `epoll_create1`, `epoll_ctl`, `epoll_wait` (Linux), `kqueue`, `kevent` (macOS) | `server/native.rb`: `rusp_poller`, `rusp_watch`, `rusp_wait`, `rusp_accept_batch` | `lib/rusp/win32/sys/epoll.h`: the epoll calls over Spinel's `poll` (`WSAPoll`), level-triggered as Rusp uses epoll; the epoll branch of `server/native.rb` compiles against it unchanged. Later: wepoll (epoll's interface over the AFD driver, a single BSD-2 C file) behind the same header, then IOCP if measured short |
| `SO_REUSEPORT` (never used: one shared listener) | `server/native.rb` | `SO_EXCLUSIVEADDRUSE` on the listener |
| `O_NONBLOCK` via `fcntl` | `net/socket.rb`, `server/native.rb`, `server/elastic.rb`, `cable/cable.rb` | Spinel's `fcntl` maps it to `ioctlsocket(FIONBIO)` |
| `MSG_NOSIGNAL`, `SIGPIPE` ignored | `net/socket.rb`, `server/native.rb`, `cable/sockets.rb` | nothing to do: Windows has no `SIGPIPE`, a closed peer is an error (`MSG_NOSIGNAL` is 0) |
| `writev` | `server/native.rb` | Spinel's layer (`WSASend` with buffers) |
| `madvise` | `server/native.rb` | a no-op (advice only) |

### Descriptor passing

| POSIX | where | Windows |
|---|---|---|
| `socketpair(AF_UNIX)`, `sendmsg`/`recvmsg` with `SCM_RIGHTS` | `server/elastic.rb` (a keep-alive connection moved to a less loaded worker), `server/native.rb` | one process has nothing to move: elastic is off on Windows (compile time). With worker processes: `WSADuplicateSocketW(socket, target_pid, &info)`, the 372-byte `WSAPROTOCOL_INFOW` written to the target's inbox pipe, `WSASocketW(..., &info, ...)` there |
| the listener inherited across `fork`, `RUSP_LISTEN_FD` across `exec` | `lib/rusp.rb`, `server/supervision.rb` | `WSADuplicateSocketW` into each worker (the blob over an inherited pipe) |

### Shared memory

| POSIX | where | Windows |
|---|---|---|
| `mmap(MAP_SHARED \| MAP_ANON)` before `fork`: the supervision board, elastic's board, rate-limit table, telemetry counters, cable's hub, SQLite's write lock | `server/supervision.rb`, `server/elastic.rb`, `security/rate_limit.rb`, `telemetry/native.rb`, `cable/cable.rb`, `record/adapters/sqlite.rb`, `server/native.rb`, `controller/web.rb` | Spinel's `mmap` (a file mapping on the paging file); in one process it is plain shared memory. With worker processes: a named mapping, `CreateFileMappingW(INVALID_HANDLE_VALUE, ..., L"Local\\rusp-<pid>-<board>")` in the master, `OpenFileMappingW` in each worker; each board holds offsets, never pointers into itself |

### Signals

| POSIX | where | Windows |
|---|---|---|
| `SIGINT`, `SIGTERM`: graceful stop | `server/native.rb`, `server/supervision.rb`, `jobs/jobs.rb` | Spinel maps Ctrl-C to `SIGINT`, Ctrl-Break to `SIGBREAK`, the console's close and shutdown to `SIGHUP`/`SIGTERM`; a stop sent to a worker is a named event `Local\rusp-<pid>-stop` it waits on beside its sockets |
| `SIGHUP`: reload | `server/native.rb` | a named event `Local\rusp-<pid>-reload` |
| `SIGCHLD` through a wake pipe | `server/supervision.rb` | the job object's completion port (`JOB_OBJECT_MSG_EXIT_PROCESS`) |
| `SIGKILL` at the shutdown deadline | `server/supervision.rb` | `TerminateProcess` |
| `kill(pid, 0)` (is it alive) | `record/adapters/sqlite.rb`, `jobs/jobs.rb`, `telemetry/native.rb` | Spinel's `kill` over `OpenProcess` |
| `Process.kill("HUP")` to the dev server's child | `cli/rusp.rb` | on Windows `Process.kill` ends a child: the dev server stops it and starts a new one on the same port |

### Filesystem and paths

| POSIX | where | Windows |
|---|---|---|
| executables without an extension (`bin/myapp`, `build/<app>-dev`, `bin/rusp`) | `cli/rusp.rb`, `exe/rusp` | `.exe`: one helper names them |
| `/proc/self/statm`, `/proc/<pid>/stat`, `mach_task_info` | `server/memory.rb`, `telemetry/native.rb` | `GetProcessMemoryInfo`, `GetProcessTimes` (Spinel's `getrusage` reads them) |
| `uname`, `getloadavg` | `telemetry/native.rb`, `cli/rusp.rb` | `lib/rusp/win32/sys/utsname.h` (the system, host and architecture), `lib/rusp/win32/rusp_win32.h` (`getloadavg` answers -1) |
| `getrandom`, `arc4random_buf` | `crypto/secure_random.rb`, `security/rate_limit.rb` | `lib/rusp/win32/sys/random.h`: Spinel's `getentropy`, which is `BCryptGenRandom` |
| `CLOCK_MONOTONIC_RAW` | `server/elastic.rb` | `lib/rusp/win32/rusp_win32.h`: `CLOCK_MONOTONIC` |
| paths the command keeps (`RUSP_HOME`, `SPINEL`) | `cli/build.sh`, `exe/rusp` | Windows names, `C:/...` (MSYS2's `cygpath -m`), so a program that is not MSYS2's reads them |
| the shell scripts (`cli/spinel_install.sh`, `vendor/sqlite/build.sh`) | `cli/`, `vendor/` | run by MSYS2's `sh` (RubyInstaller's Devkit has it); no exported `TMP` name |

### Coroutines

Rusp's request coroutines (`server/park.rb`, streaming responses) are
Spinel's fibers. On Windows Spinel switches them with its own x64 context
switch (`lib/win32/sp_win32_ctx.c`), which saves the TEB's stack base and
limit with the registers, so each fiber's stack is, to Windows, the
thread's stack while it runs (guard page, unwinding). Rusp has no
coroutine code of its own to port.

### TLS

Rusp's TLS is its own (`net/tls.rb`: X25519, AES-GCM, P-256, RSA, in C
with no OpenSSL), so it compiles on Windows as anywhere; randomness is
`BCryptGenRandom`. Spinel's optional `openssl` package needs MSYS2's
`mingw-w64-ucrt-x86_64-openssl` to build, and nothing in Rusp requires it.

### Database client libraries

| library | Windows |
|---|---|
| SQLite (vendored, `vendor/sqlite/build.sh`) | compiles with MinGW gcc; a static archive for built apps, and a `.dll` for Fluxpinel (`build.sh shared`) |
| libpq (PostgreSQL) | MSYS2 `mingw-w64-ucrt-x86_64-postgresql` (`libpq.dll`), or the EDB installer's `libpq.dll`; linked by name as on POSIX |
| libmysqlclient (MySQL) | MSYS2 `mingw-w64-ucrt-x86_64-libmariadbclient`, or MySQL's Connector/C |

## Design

One code path. Windows code is chosen at compile time, behind `#ifdef
_WIN32` in C that both compile, or in headers only a Windows build reads
(`lib/rusp/win32/`, put first on the include path by `rusp build` and
`cli/build.sh` on Windows only). No second server.

### Step 1: one process

The server serves as `RUSP_WORKERS=0` does on POSIX: one process, its
event loops on Spinel's threads (`RUSP_THREADS`), elastic off, under the
supervisor above (crash recovery, graceful stop on the console's events).
This is what 0.1.0.alpha4 ships on Windows.

### Step 2: worker processes without fork

- **Workers** are the same executable started again with a role:
  `CreateProcessW` of `GetModuleFileNameW`'s path with `RUSP_WORKER=<n>`,
  the master's pid and the boards' names in the environment. Each worker
  boots the app itself (no copy-on-write), so the default is fewer workers
  than cores.
- **The listener** is bound once by the master with
  `SO_EXCLUSIVEADDRUSE` and duplicated into each worker with
  `WSADuplicateSocketW(listener, worker_pid, &info)`; the
  `WSAPROTOCOL_INFOW` goes down an anonymous pipe the worker inherits, and
  the worker makes it a socket with `WSASocketW(FROM_PROTOCOL_INFO, ...,
  &info, 0, WSA_FLAG_OVERLAPPED)`. Every worker accepts on the one
  listener (Windows has no `SO_REUSEPORT` balancing; a shared listener is
  its model).
- **The event loop** stays readiness-based, the model Rusp's loop is
  written for: `WSAPoll` first (in Spinel's layer today), then wepoll
  (epoll over `\Device\Afd`, O(ready) instead of O(watched)) behind
  `lib/rusp/win32/sys/epoll.h`, with no change in `server/native.rb`. IOCP
  (completion, kernel-owned buffers) only if wepoll is measured short: it
  reaches into the loop's buffering and would be a second design to keep.
- **The supervisor** puts its children in a job object
  (`JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`), learns of an exit from the job's
  completion port (`JOB_OBJECT_MSG_EXIT_PROCESS`, the `SIGCHLD` of
  Windows, which also wakes its loop through a thread that posts to the
  loop's wake socket), asks a child to stop with a named event
  (`Local\rusp-<pid>-stop`) the child watches beside its sockets, and ends
  it with `TerminateProcess` at the deadline.
- **Shared memory**: each board is a named file mapping
  (`CreateFileMappingW` on the paging file, `Local\rusp-<pid>-<board>`),
  created by the master before the workers start and opened by name in
  each; the boards keep offsets, not pointers.
- **Elastic** moves a connection with `WSADuplicateSocketW` to the target
  worker's pid and the blob through its inbox pipe, in place of
  `SCM_RIGHTS`.
- **Reload**: the master starts the new executable as a new generation,
  hands it the listener the same way, and drains the old workers once the
  new ones report ready on the board.
- **Signals**: the console's Ctrl-C and Ctrl-Break (`SetConsoleCtrlHandler`,
  in Spinel's layer) stop the master gracefully; the master stops workers
  with their named events; `bin\myapp.exe reload <pid>` sets the reload
  event; a Windows service is `SERVICE_CONTROL_STOP` mapped to the same
  graceful stop.

### WSL2

Nothing above needs WSL2. WSL2 remains the way to run the Linux toolchain
on Windows today, and the way to get POSIX behavior on Windows exactly
(worker processes, elastic workers) before step 2.
