# The C engine: what moves from Ruby to C next, and where the boundary stays

An audit, with measurements, of the direction "the engine is C, only the
DSL is Ruby". It answers three questions for each layer of `lib/rusp`:
what it costs in the binary, what it costs per request (allocations and
instructions), and whether it widens Spinel's whole-program typing. From
that it ranks the next moves to C, says what must stay Ruby, and sets the
rules for C written in Rusp.

Measured 2026-12-26 on master `b86b51c`, Spinel `76523c45`
(`SPINEL_VERSION`), macOS arm64, 8 cores, load average 260-340 the whole
time. No framework code was changed. Only counters that do not depend on
load are used for the per-request numbers (instructions retired,
allocations). Sample shares are the one exception, and are marked `≈`.

## Summary

1. **Hand-written C is 2% of the machine code today.** The `ffi_source`
   functions (`rusp_*`) are 40 KB of hello's 2.15 MB of `__text`, and 70 KB
   of the page app's 6.43 MB. That C already does the parts where C wins
   most: syscalls, the head parse, escaping, crypto, gzip, the SQLite
   binding and row streaming, WebSocket frames, and telemetry. The
   supervisor's decision core joins them on branch `footprint-round5`
   (`d9716aa`, not on master yet: hello -82,608 bytes).
2. **Half of hello's code is not Rusp's.** The Spinel runtime archive is
   1,008 KB of hello's 2,154 KB of code (47%), and 1,269 KB of page's and
   CRUD's (20%). Its largest member is the polymorphic cold paths
   (`sp_poly_cold.o`): 297 KB in hello, 381 KB in page. These exist because
   values widen to `untyped`. Moving Rusp code to C does not remove runtime
   code that Ruby code still reaches. Narrowing types does.
3. **The engine is a minority of a request's instructions.** For hello
   `/users/42`, 17-19k instructions per request: kernel 36%, GC 19%, the
   event loop and HTTP code ≈24%, dispatch, controller and action ≈18%,
   router ≈5%.
   For the page (345k instructions): SQLite 27%, the loop (mostly
   `sendto`) 24%, the template and its C escaping 21%, record code 16%.
   Moving all of the Ruby engine to C would save part of that ~25-35%,
   not the 2x that separates Rusp from hand-written C on these routes.
4. **The largest size item that grows with the app is engine code
   specialized per model.** Spinel copies record class methods that call
   `self`'s constructor into every model class. `load_rows_with` and
   `load_rows_written` alone are 233 KB in page (5 copies) and 183 KB in
   CRUD (4 copies). Counting every copied method, the extra copies are
   about 60-80 KB per model class. An app with 31 models (Campfire)
   carries an estimated 2 MB of them.
5. **The largest allocation item is request-body decoding.** CRUD
   `POST /articles` allocates 299 objects per request. `Params`
   (`flatten_json`, `wrap`, `require`, `permit`) and the JSON parser account
   for at least 74 of them directly, and most of the ~200 String and Array
   allocations whose calling site the report does not record.
6. **The largest syscall item is in C already, and fixable there.** SQLite
   takes a WAL read lock (`fcntl`) for every statement: 7.7% of CRUD
   `show`'s busy samples, 3.2% of the page's.
7. **The engine is not what widens typing.** The server layer has 54-65
   widened slots per app. Record has 941-990, migrations 245-251, view
   173-178 and controller 166-167. The widening sits in the API that apps
   call with Symbols, Strings and Hashes (`initialize(**opts)`, `[]`,
   `where`, `belongs_to`, `column`, `render`, `as_json`). That API stays
   Ruby. The framework has no `send`, `to_sym`, `define_method` or
   `method_missing`; the only dynamic test left is one `respond_to?(:to_json)`
   in `support/json.rb:658`.

## Method

**Builds.** Each app was built with the exact Spinel command `rusp build`
runs (captured from `ps` during a build), into a scratch directory:

| App | Command (besides `-o`) |
|---|---|
| hello | `build/hello.main.rb -D RUSP_WEBSOCKETS=false -D RUSP_ASSET_EXTRAS=false -D RUSP_INERTIA=true -D RUSP_SUPERVISION_TREE=false --cc="cc -Wl,-exported_symbol,_main"` |
| page | `examples/page/build/main.rb --link build/sqlite/nofts/librusp_sqlite3.a -D RUSP_SEARCH=false -D RUSP_WEBSOCKETS=false -D RUSP_ASSET_EXTRAS=false -D RUSP_SUPERVISION_TREE=false --cc=...` |
| CRUD | `bench/crud-rusp/build/main.rb`, the same flags as page |

Each app has a release build, a `--profile` build (the same `-O2` code with
`-g`, frame pointers and a symbol map) whose dSYM was kept, and a
`--warn-widen -c` run.

**Size attribution.** Each function's address range in the dSYM
(`DW_TAG_subprogram`, `llvm-dwarfdump --debug-info`) is attributed to its
`decl_file`. Spinel's `#line` directives make that the `.rb` file the
method is written in, so a callee inlined into a method counts toward the
caller's file. `ffi_source` functions have no `#line`, so they go to the
`.rb` file whose heredoc defines them. Code outside every DWARF function
is attributed by symbol: SQLite (symbols defined in
`librusp_sqlite3.a`) or the Spinel runtime archive (`libspinel_rt.a`,
broken down by archive member). The profile builds' `__text` equals the
release builds' to within 160 bytes for page and CRUD, so the attribution
holds for the shipped binaries.

**Instructions per request.** `bench/pidstat` (`proc_pid_rusage`,
`ri_instructions`, kernel included) on the worker before and after 1,000
requests. The server runs with `RUSP_WORKERS=1 RUSP_ELASTIC=0`, and
recycling is off. The requests go over one keep-alive connection after 500
warm-up requests. `depth 16` sends 16 requests in one write and reads 16
responses; `depth 1` sends one at a time. Each figure is the median of 5
runs (3 for hello at depth 1), and the master process is counted apart. Medians moved by up to 12%
between sessions on this machine (GC cycles fall in or out of a
1,000-request window), so the ranges are given too.

**Allocations per request.** `SPINEL_ALLOC_REPORT` with
`SPINEL_ALLOC_SITES=1` and the dump signal moved to `USR2`. The worker is
dumped before and after 1,000 requests, and the difference is divided by
1,001 (the request that triggers the dump is counted too). A site is the
C function that called the allocator. Where that function is a runtime
helper (`sp_PolyArray_new`, `sp_str_concat`), the report keeps only one
frame, so the Ruby caller is not known.

**CPU share per layer.** `sample` on the profile build's worker, run for
15-20 s while 4 clients keep it busy. That gave 3,600-15,000 busy samples
per route. Blocked waits (`kevent`, `rusp_wait`) are left out. Each sample
counts toward the nearest stack frame whose address the line table maps
to a Rusp or app `.rb` file. SQLite gets its own row, and kernel, GC and
runtime work count toward the Ruby code that called them. The share is of
CPU time, not of instructions. The `≈ ins/req` column multiplies it by the
measured instructions, which is only an estimate.

The scripts are reproducible from the description above. They are not
checked in, because they are audit tools, not part of Rusp.

## Measured: the binaries

| | hello | page | CRUD | hand-written C (docs) |
|---|--:|--:|--:|--:|
| binary, `rusp build` (master `b86b51c`) | 2,641,776 | 7,275,208 | 7,258,616 | 53 K / 40 K / 50 K |
| `__text` | 2,217,792 | 6,427,860 | 6,415,956 | |
| hello as one C unit (`--jobs=1` behaviour) | 2,575,112 (`__text` 2,154,540) | | | |
| hello as one unit, without `RUSP_INERTIA=true` | 2,575,112 (identical) | | | |

`rusp build` compiled hello's generated C in 8 parts: the size matches
`--jobs=8` to the byte. A direct Spinel run with the same flags compiled
one unit, because the unit is at Spinel's 4 MB split threshold (see "Not
C"). A part cannot inline what another part defines,
and the 8-part build is 66,664 bytes larger than a single unit. The
instructions per request are the same within noise:

| hello, `depth 16`, worker instructions per request | `/json` | `/users/42` |
|---|--:|--:|
| one unit | 11,952 / 12,785 | 19,413 / 19,432 |
| 8 parts (`rusp build`) | 11,923 / 12,156 | 18,378 / 18,338 |

The hello figures below are for the single unit, which is the build the
profile build matches.

## Measured: machine code per layer, and widening

Bytes of `__text` by the `.rb` file the code is written in, folded into
layers. "widened" counts `spinel --warn-widen` slots (a parameter or return
that became `untyped`) per layer.

| Layer | hello | page | CRUD | widened hello / page / CRUD |
|---|--:|--:|--:|--:|
| Spinel runtime archive (`libspinel_rt.a`) | 1,008,372 (46.8%) | 1,268,812 (19.7%) | 1,269,184 (19.8%) | - |
| record (`lib/rusp/record`, without migrations and the SQLite adapter) | - | 2,003,772 (31.2%) | 1,973,100 (30.8%) | 0 / 941 / 990 |
| SQLite (vendored, no FTS5) | - | 917,412 (14.3%) | 917,412 (14.3%) | - |
| server: event loop, HTTP, supervisor (`server/server.rb`, `request`, `response`, `params`, `park`, `native`, `http_guard`) | 384,708 (17.9%) | 424,484 (6.6%) | 444,432 (6.9%) | 54 / 59 / 65 |
| controller (`app`, `controller`, `web`, `uploads`, `page_cache`, `api`, ...) | 236,840 (11.0%) | 360,948 (5.6%) | 360,208 (5.6%) | 119 / 166 / 167 |
| record migrations (`migration.rb`, `schema`) | - | 327,804 (5.1%) | 326,880 (5.1%) | 0 / 245 / 251 |
| view (`helpers`, `form_builder`, `i18n`, `live`, ...) | 87,448 (4.1%) | 194,088 (3.0%) | 203,712 (3.2%) | 92 / 173 / 178 |
| routing (`router`, `constraints`, `redirect_controller`) | 111,668 (5.2%) | 97,268 (1.5%) | 132,420 (2.1%) | 34 / 39 / 54 |
| Spinel packages and builtins (`io/buffer`, `enumerable`, ...) | 44,552 (2.1%) | 140,828 (2.2%) | 140,340 (2.2%) | 12 / 70 / 70 |
| Spinel-synthesized (constructors, `sp_user_*_dispatch`) | 47,184 (2.2%) | 130,924 (2.0%) | 129,800 (2.0%) | - |
| the app and its generated files (`tmp/rusp/*.rb`, views, dispatch, attributes) | 17,384 (0.8%) | 116,576 (1.8%) | 78,880 (1.2%) | 3 / 67 / 50 |
| support/json | 45,436 (2.1%) | 41,888 (0.7%) | 41,820 (0.7%) | 16 / 18 / 18 |
| support (logging, maintenance, rails_compat, ...) | 24,360 (1.1%) | 59,872 (0.9%) | 60,856 (0.9%) | 2 / 6 / 6 |
| telemetry | 38,460 (1.8%) | 33,368 (0.5%) | 33,440 (0.5%) | 13 / 16 / 16 |
| generated C with no `#line` (GC scanners, globals, procs) | 22,140 (1.0%) | 45,816 (0.7%) | 45,320 (0.7%) | - |
| `lib/rusp.rb` | 26,476 (1.2%) | 34,100 (0.5%) | 33,964 (0.5%) | 7 / 7 / 7 |
| record SQLite adapter | - | 47,836 (0.7%) | 50,692 (0.8%) | 0 / 15 / 15 |
| crypto | 10,752 (0.5%) | 21,292 (0.3%) | 21,048 (0.3%) | 0 / 0 / 0 |
| libc inline helpers (SDK headers) | - | 25,100 (0.4%) | 22,476 (0.4%) | - |
| server/supervision (C core + glue) | 10,484 (0.5%) | 11,860 (0.2%) | 10,972 (0.2%) | 1 / 3 / 3 |
| cable (built without WebSockets) | 3,344 (0.2%) | 13,984 (0.2%) | 14,156 (0.2%) | 9 / 10 / 10 |
| view/escape (C) | 5,740 (0.3%) | 11,560 (0.2%) | 7,920 (0.1%) | 1 / 3 / 2 |
| server/elastic | 6,752 (0.3%) | 8,944 (0.1%) | 9,016 (0.1%) | 1 / 3 / 3 |
| **of which hand-written C (`rusp_*` functions, all files)** | **40,244** | **69,748** | **63,836** | |

Inside the server layer, hello: `Supervisor` 148,848 bytes, `EventLoop`
132,488, the rest of `server.rb` 12,480; `response.rb` 35,376, `params.rb`
27,724, `request.rb` 14,464. Inside routing (hello): matching (`walk`,
`static_route`, `dynamic_route`, `recognize`) is 4,700 bytes, and the
routes DSL and boot code are 106,968 (`Router#add` 28,592, `#resources`
23,000).

Code that hello's requests never run is still linked, because the generic
dispatch reaches it. That includes `view/helpers.rb` at 76,768 bytes
(`rusp_render_into`, `rusp_render_cached_collection`: hello renders no
template), the cookie, session and encrypted-cookie code in `web.rb`
(70,668), `uploads.rb` (23,552) and `maintenance.rb` (17,936).

**The Spinel runtime archive, by member** (the code linked into the
binary):

| Member | hello | page | What reaches it |
|---|--:|--:|---|
| `sp_poly_cold.o` (boxed-value operations: `==`, `hash`, `<=>`, `join`, `inspect`, `to_a` on `untyped`) | 296,832 | 380,728 | widened values (1,450 functions in hello) |
| `sp_cold.o` | 82,424 | 99,076 | error and slow paths |
| `sp_bigint.o` | 59,508 | 59,956 | Integer overflow promotion |
| regexp (`re_compile`, `re_exec`, `sp_re`, `re_spinel`, `re_utf8`) | 102,336 | 110,136 | any reachable regexp |
| `sp_str.o` + `sp_str_cold.o` | 78,008 | 95,380 | Strings |
| `sp_exc.o` | 44,288 | 46,148 | exceptions |
| `sp_pack.o` | 21,212 | 45,460 | `pack`/`unpack` |
| `sp_array`, `sp_hash`, `sp_io`, `sp_time`, `sp_slab`, `sp_fiber`, `sp_gc`, ... | the rest | the rest | |

**Per-model copies.** Spinel compiles an inherited class method
separately for each class it is called on, when the method calls
`self`'s own methods. Record's loaders call `rusp_blank(info)` on `self`,
so each model gets its own copy. The comment in `record/base.rb:1936` notes this.

| Method (class side, `record/base.rb`) | page: copies, bytes | CRUD: copies, bytes |
|---|--:|--:|
| `load_rows_written` | 5, 120,364 | 4, 91,696 |
| `load_rows_with` | 5, 113,248 | 4, 91,488 |
| `find` | 5, 37,900 | 4, 27,612 |
| `create!` | 5, 28,616 | 4, 21,220 |
| `update` | - | 5, 45,932 |
| every model-class method, copies beyond the first | 288,511 | 248,221 |

Page has 3 models plus `ApplicationRecord` and `Record` (5 receiver
classes); CRUD has 2 plus those two. Each additional model adds about
60-80 KB.

## Measured: per request

**Instructions** (worker only, median of 3-5 runs × 1,000 requests; ranges
are across sessions) and **allocations** (objects and bytes per request):

| Route | depth | instructions/req | objects/req | bytes/req |
|---|--:|--:|--:|--:|
| hello `/` | 16 | 11,691 (10.9k-15.0k) | 4.20 | 686 |
| hello `/` | 1 | 67,157 | | |
| hello `/json` | 16 | 12,173 (11.7k-14.8k) | 4.16-4.24 | 684-704 |
| hello `/json` | 1 | 66,658 | | |
| hello `/users/42` | 16 | 17,284-19,432 | 11.22 | 1,053 |
| hello `/users/42` | 1 | 74,873 | | |
| page `/rooms/1` (22.5 KB HTML) | 16 | 345,405 | 34.17 | 3,822 |
| page `/rooms/1` | 1 | 412,285 | | |
| page `/rooms/1/messages.json` | 16 | 337,052 | 40.24 | 4,534 |
| CRUD `GET /articles/42` | 16 | 75,940 | 31.21 | 3,492 |
| CRUD `GET /articles?page=3` | 16 | 241,245 | 24.21 | 2,406 |
| CRUD `POST /articles` (JSON body, commit) | 1 | 671,861 | 299.13 | 20,815 |

For comparison, the hand-written C server retires 5,320 instructions per
pipelined `/json` request, all processes, 8 workers
(`docs/performance-http.md`, Part 4). That figure is from another harness,
so compare its order of magnitude only.

What hello allocates (each is 1 per request unless noted):

* `/json`: `Rusp::Request`, `Rusp::Response`, the controller, and the
  action's `{ message: }` Hash. The read chunk String is 1/16 per request
  at depth 16.
* `/users/42` adds the route's value Array (`Router#walk`), the
  route-params Hash (`Router#dynamic_route`) and its copy
  (`StrStrHash_dup`), the `id` segment String (`byteslice`), `Rusp::Params`,
  and the action's interpolated String.

So in hello the engine owns 2 objects per request (Request, Response) plus
the read chunk, and 5 more on a route with a dynamic segment. The rest
belong to the app.

**CPU share per layer** (`≈`: sample share × measured instructions):

| Owning layer | hello `/users/42` | page `/rooms/1` | CRUD show | CRUD create |
|---|--:|--:|--:|--:|
| server (loop, HTTP); kernel work it does included | 76.2% ≈ 13.2k | 23.5% ≈ 81k | 29.4% ≈ 22.3k | 34.0% ≈ 228k |
| ... of which kernel (`read`, `sendto`) | 36.0% | 13.9% | 8.3% | 17.5% |
| ... of which GC | 15.7% | 0.8% | 5.4% | 2.9% |
| controller (app.rb, controller.rb, web.rb) | 14.6% ≈ 2.5k | 8.0% ≈ 28k | 7.6% ≈ 5.8k | 3.6% ≈ 24k |
| routing (matching) | 4.6% ≈ 0.8k | 1.9% ≈ 6.6k | 3.5% ≈ 2.7k | 0.2% |
| app and generated code (action, template, attributes) | 3.9% | 21.4% ≈ 74k | 3.5% | 3.8% |
| ... of which C escaping called from the template | | 10.9% | | |
| record | - | 10.1% ≈ 35k | 25.8% ≈ 19.6k | 25.1% ≈ 168k |
| record SQLite adapter (its `fcntl`/`pwrite` included) | - | 6.3% ≈ 22k | 11.4% ≈ 8.7k | 21.8% ≈ 146k |
| SQLite engine | - | 27.2% ≈ 94k | 16.6% ≈ 12.6k | 9.9% ≈ 67k |
| server/params + support/json | 0.7% | 0.2% | 0.6% | 7.4% ≈ 50k |

Across the whole process, by what the CPU was doing at the leaf:

| Leaf | hello `/users/42` | page | CRUD show | CRUD create |
|---|--:|--:|--:|--:|
| kernel (syscalls) | 36.1% | 17.2% | 16.3% | 36.9% (`pwrite` 14.6%) |
| GC | 18.6% | 3.8% | 10.3% | 8.7% |
| Spinel runtime (allocation, String, Hash, dispatch helpers) | 14.4% | 13.4% | 21.2% | 19.2% |
| Rusp and app Ruby code | 26.6% | 25.2% | 23.1% | 20.1% |
| Rusp C fragments | 1.0% | 12.7% | 7.5% | 1.2% |
| SQLite | - | 27.2% | 16.6% | 9.9% |

Notable leaves: `__fcntl` (the SQLite WAL read lock) is 7.7% of CRUD
show's busy samples and 3.2% of the page's. `_platform_memmove` is 6.0% of
the page (copying the 22.5 KB body). `sp_fstr_mark` is 2-5% everywhere:
the runtime marks the interned-literal table on every collection,
already reported upstream in `docs/native-audit.md`.

## The ranked move list

Gain is per move, measured where the table says "measured" and estimated
from the tables above otherwise. Effort is S, M or L. Risk is about
behaviour, security and other agents' areas. The rank weighs gain against
effort × risk.

| # | Move | Bytes | Allocations | Instructions | Effort | Risk |
|--:|---|--:|--:|--:|:--:|:--:|
| 1 | Record loaders: one generic row loop over the C row store; per model only the generated fill | page -190 to -290 KB, CRUD -140 to -250 KB (measured copies); about -60 to -80 KB per extra model (Campfire ≈ -2 MB, est.) | 0 | ≈ 0 to -3% on reads | M | M |
| 2 | Request bodies and query strings decoded into `Params` in C (JSON, urlencoded), materialized lazily | ≈ -30 to -40 KB | CRUD create: -74 attributed, ≈ -100 to -150 of 299 (est.) | CRUD create ≈ -7% (≈ -50k of 672k) | M | M-H (untrusted input) |
| 3 | SQLite: one read transaction per event-loop pass, not one WAL lock per statement (C already) | 0 | 0 | CRUD show ≈ -5 to -7%, page ≈ -2 to -3% (`fcntl` 7.7% / 3.2%) | S-M | M |
| 4 | Response bodies sent without the copy into the output buffer (`writev` of head + scratch body, in C) | ≈ 0 | 0 | page ≈ -3 to -6% (`memmove` 6.0%) | S-M | M |
| 5 | Route matching returns offsets from C; the params Hash is built on first use | ≈ -3 KB | -2 to -3 per dynamic route | hello `/users/42` ≈ -0.5k of 17-19k | S | L-M |
| 6 | One record's JSON straight from the row (C), when the model does not override `as_json`/`serializable_hash` | ≈ -20 KB | -2 to -4 | CRUD show ≈ -4 to -6% (record/json is 8.2%) | M | M |
| 7 | Event loop and HTTP framing in C: `readable`/`process`/`flush`/`tick`, `Parser#parse`, `Response#write_to`; Request and Response stay Ruby objects that C fills | ≈ -140 KB (≈210 KB of Ruby becomes ≈60-70 KB of C, at `d9716aa`'s ratio) | 0 to -1 | hello `/users/42` ≈ -2.5k to -3.5k of 17-19k (≈ -15 to -20%: the loop and HTTP Ruby code is ≈24%, and C is not free); page and CRUD ≈ -2 to -5% | L | H |
| 8 | The rest of the supervisor (fork, placement, reexec) after `d9716aa` | ≈ -50 to -70 KB | 0 | 0 per request | M | M |

**Moves 2-5 landed** (2026-12-26, measured as above: worker instructions
per request, median of 5 × 1,000, each pair run back to back; objects from
the allocation report):

| Move | Route | instructions/req before → after | objects/req before → after |
|---|---|--:|--:|
| 2 | CRUD `POST /articles` (depth 1) | 675,663 → 624,464 (-7.6%) | 299.5 → 154.0 |
| 2 + 3 | CRUD `GET /articles?page=3` (depth 16) | 237,479 → 227,754 (-4.1%) | 24.3 → 21.2 |
| 3 | CRUD `GET /articles/42` (depth 16) | 71,317 → 61,350 (-14.0%) | 31.3 → 31.2 |
| 3 | page `/rooms/1` (depth 16) | 345,438 → 330,583 (-4.3%) | 34.2 → 34.2 |
| 4 | page `/rooms/1` (depth 1, median of 3 runs) | 399,729 → 392,940 (-1.7%) | 34.2 → 34.2 |
| 4 | page `/rooms/1` (depth 16) | 333,827 → 332,371 (-0.4%) | 34.2 → 34.2 |
| 5 | hello `/users/42` (depth 16, median of 3 runs) | 19,418 → 18,649 (-4.0%) | 11.3 → 9.2 |
| 5 | page `/rooms/1` (depth 16) | 332,613 → 328,506 (-1.2%) | 34.2 → 32.2 |

Move 4's copy is cheap in instructions (a vectorized `memmove`); what the
profile showed as 6% is memory traffic, which the instruction counter does
not see. Pipelined, only the last body of a pass's output goes out apart.
The binaries grew: hello 2,575,112 → 2,624,728 bytes, page 7,275,176 →
7,357,880 (the Ruby decoder stays, for `to_h`, iteration and the inputs C
declines; the 8-part split moves these by tens of KB from build to build).

Already C or not on these paths, so no move is listed for them: gzip
(compressed once per cached page), telemetry counters (one predicted
branch when off), timers (in the loop's `tick`), WebSocket frame scanning,
unmasking and the cross-worker hub (`cable.rb` fragments; at 1,000
subscribers the user-space share of a broadcast is gone from the profile,
`docs/performance-websockets.md`), HTML/JSON escaping, crypto.

### 1. Record loaders, once

`load_rows_with` and `load_rows_written` (`record/base.rb:1918-2000`) are
the engine's row loop: the query cache, STI, the column map and mask, and
`rusp_fill` per row. Spinel copies them into every model because they call
`rusp_blank` on `self`. The same happens to `find`, `create!` and
`update`. Rows already stream through C (`rusp_rr_*`, `rusp_sq_json_cells`),
so the move is:

* C keeps the decoded row (the `rusp_rr_*` store already does) and runs
  the query cache keyed on SQL and binds, holding the cached rows' bytes in
  C rather than as copied records.
* One Ruby loop, an instance method of `TableInfo` and not specialized per
  model, asks C for rows and calls one per-model entry point: the generated
  `rusp_blank` plus `rusp_fill_cols(st)` from `tmp/rusp/attributes.rb`. That
  entry point is the only per-model code.

Most of the size comes from de-specializing the loop, which plain Ruby can
also do. C is what lets the cached rows stop being Spinel records (fewer
copies, less GC marking). Gain: 190-290 KB on page and 140-250 KB on CRUD
today, and it scales with the number of models. Risk: record semantics
(STI conversion, `after_find`/`after_initialize`, the query cache on
SQLite, PostgreSQL and MySQL). The data-layer owner should do it with the
parity suites.

**Done.** Record's inherited class methods (`find`, `find_one`,
`load_records`, `load_rows`, `create`, `create!`, `update`, `update!`,
`destroy`, `columns_hash`, `table_info`) now hand `self` to one method of
Record (`rusp_find_in`, `rusp_load_records_of`, `rusp_rows_of`,
`rusp_read_rows`, ...), so the row loop is compiled once; per model
there remain `rusp_blank`, `rusp_new` and the generated `rusp_fill_cols`,
and `TableInfo` is the per-class table the loop reads. A class value's own `new` is never called from the
shared code: Spinel dispatches it over every class of the program, which
doubled the binary in a first attempt. An INSERT ... RETURNING fills the
saved record itself. The query cache keeps its rows in the C row store
(`rusp_rr_capture`), and a cached answer is read by the same loop. With
the typing fixes that followed (typed constant tables, class-valued
returns), measured the same way as above, before -> after:

| | page | CRUD | hello |
|---|--:|--:|--:|
| binary | 7,275,208 -> 6,895,272 | 7,258,616 -> 6,944,808 | 2,641,768 (unchanged) |
| `__text` | 6,427,860 -> 6,067,120 | 6,400,764 -> 6,110,380 | |

| Route | instructions/req | objects/req |
|---|--:|--:|
| page `/rooms/1` (depth 16) | 371k -> 365k | 34.2 -> 31.2 |
| page `/rooms/1/messages.json` | 366k -> 362k | 40.3 -> 37.2 |
| CRUD `GET /articles/42` | 98.9k -> 95.5k | 31.4 -> 28.2 |
| CRUD `GET /articles?page=3` | 265k -> 253k | 24.3 -> 24.2 |
| CRUD `POST /articles` (depth 1) | 909k -> 873k | 299.8 -> 293.1 |

Typing the return of `Record.all` as a Relation was tried and left out:
it lets the C compiler inline the Relation methods into each of the ~60
class-side delegators (`where`, `order`, ...), 116 KB more `__text` in
CRUD for no measurable gain.

### 2. `Params` decoded in C

`POST /articles` makes 299 objects. The attributed part: `Params.flatten_json`
23, `Params.wrap` 16, `Params#require_key` 9, `Params#permit` 8,
`Parser#parse` 5, `Request#header` 4, the JSON parser's strings 7. The
unattributed String and Array helpers (34 `String_new_inline_len`, 28
`PolyArray_new`, 13 `str_concat`, 12 `byteslice`, 8 `sub_range`, 6
`strip`) come mostly from the same walk.

The move: one C pass over the body (JSON, or `application/x-www-form-urlencoded`
with `a[b][c]` keys) into a flat table in a C buffer: key path, value
offset and length, and type. `Params` becomes a thin Ruby view over it that
makes a String only when a value is read, the way `rusp_header_find`
already reads a header from the raw head. `require`, `permit` and `expect`
are a filter over key paths, done in C. `to_h` and the `Hash`-like reads
stay as they are: apps pass `params` to `Model.new`, merge it, and iterate
it. The parser reads untrusted bytes, so it needs a fuzz target (see the
rules) with a differential check against the Ruby parser it replaces.
Gain: about 100-150 objects and ≈7% of a JSON write. Every form post and
query string benefits too: CRUD index's `parse_query` makes 2 objects per
request.

*Done:* `Rusp::ParamsNative` (`server/params.rb`) decodes the body and the
query string into an arena (a binary String the `Params` owns) on the
first read; `[]`, `key?`, `fetch`, `require`, `permit` and `expect` read
single values out of it, and `require` is a view under a prefix. Anything
that needs the whole table builds it with the Ruby decoder, as before. C
declines (and Ruby decodes) whatever it does not decode exactly as Ruby
does: malformed JSON, an object member repeated with an object value, a
top-level value that is not an object, invalid UTF-8 in a form field, or
more than `RUSP_MAX_PARAMS` entries. Fuzzed by `params` (ASan, in
`native.rb`) and by `params-json` / `params-form` in `parsers.rb`, which
compare every value and every `require` table with the Ruby decoder's.

### 3. One read transaction per pass

C and Rust run each request's statements under one lock. Rusp's SQLite
adapter takes a WAL read lock per statement: `__fcntl` is 707 of CRUD
show's 9,149 busy samples, and 478 of the page's 15,078. The fix is to
`BEGIN` lazily at the first read of an event-loop pass and end it when the
pass ends. A write upgrades in place, and a parked request ends its own.
The pass is short, so checkpoints are not held off. The data agent owns
it. This is C (the fragment in `record/adapters/sqlite.rb`) and Ruby glue
in the loop's pass hooks (`$rusp_in_pass`, which the group commit already
uses).

*Done:* the per-request snapshot of a GET (`DB.request_begin`) now
outlives the request inside an event loop's pass (`$rusp_read_pass`,
single-threaded workers): the loop ends it (`Rusp.read_end`) before it
reads a socket (`EventLoop#before_read`) and when the pass ends, so
pipelined requests from one read share it and no request runs on a
snapshot older than its own arrival. Writes, transactions and `execute`
end it first, as they did.

### 4. No copy of the body

The page's 22.5 KB body goes from the template's scratch String into the
loop's output buffer, then to `sendto`: `memmove` is 6% of the page. When
the response is the only one in a pass's output (unpipelined, or the last
one), `rusp_write_all` can take two pieces, head and body, and `writev`
them. The network agent owns this.

*Done:* a body of 8 KB or more is left out of the output buffer
(`Response#rusp_body_apart`) and `EventLoop#flush_apart` writes head and
body with one `writev` (`Native.rusp_writev2`). Another answer behind it,
held answers (group commit) or a socket that stops taking bytes copy what
is left into the buffer, as before.

### 5. Route matching from C

Matching is 4.7 KB of code and ≈5% of hello `/users/42`, but each dynamic
route allocates the value Array, the params Hash and its copy. A C trie
over the path bytes can return segment offsets, so that `params[:id]`
slices only what is read. The DSL that builds the trie stays Ruby, and the
trie is built at boot as it is now.

*Done:* `Rusp::RouteNative` (`routing/router.rb`) holds a copy of the trie
(built at the first dynamic match) and answers the leaf and the segments'
offsets; the request keeps up to two of them and `Request#rusp_path_param`
slices one when it is read. Routes with segment constraints, more than two
segments or request constraints get the Hash as before. Fuzzed by `route`
(ASan) and, against `Router#walk`, by `route` in `parsers.rb`.

### 6. One record's JSON from the row

The index already streams JSON from the statement (`Relation#rusp_stream_json`).
`show` builds the record, then walks it in `Record#rusp_json_into`
(24-33 KB, 8.2% of show). When `rusp build` sees that the model overrides
none of `as_json`, `serializable_hash` or `to_json_with`, `render json:
record.to_json_with(...)` can stream the row the way the index does.
A model that overrides one keeps the Ruby path.

### 7. The event loop and HTTP in C

This is the largest per-request gain on small requests: in hello, the
loop's own Ruby code and runtime calls (not the kernel or GC) are ≈19% of
`/users/42`, and request, response and params ≈5%. It is also the largest
risk. The loop carries WebSocket upgrades and hand-off, parking, group
commit, elastic placement, streaming, backpressure, telemetry and the
Fluxpinel interpreter fallback (`Native::INTERPRETED`), and another agent
owns it now.

It saves almost no allocations, because `Request`, `Response` and the
controller are the app's objects. C can fill them, but they stay Spinel
objects. GC (16% of hello `/users/42` inside the loop) and the kernel (36%)
do not move.

Done in steps, each A/B'd with the instruction counter:

1. `Parser#parse` entirely in C, filling the Request's fields from one
   call.
2. `Response#write_to` for the common shapes.
3. `readable`/`process`/`flush`, with Ruby keeping the hooks for cable,
   parking and streams as calls out of the C loop.

### 8. The supervisor's remainder

`d9716aa` moved the decision core and cut 82,608 bytes from hello. What
stays (`Supervisor#run`, `child_exited`, `reexec`, placement) is boot and
exit code, with no per-request cost. Move it when the supervisor agent's
branch lands.

## Not C, but measured on the way

These are cheaper than any move above and need no C:

* **Split builds.** `rusp build` compiled hello in 8 parts, which costs
  66,664 bytes (2.5%) and changes no instruction count (table above).
  Spinel splits, unasked, a generated unit of 4 MB or more, and hello sits
  at that line: `-c` writes 3.83 MB. Spinel run by hand with the same
  flags (source path relative, not absolute) compiled one unit, and
  `--timing` showed no split phase. Passing `--jobs=1` to release builds
  would make the size stable. It would also make it smaller, at the price
  of a longer compile (one core: 171 s against 56 s for the 8 parts, on
  this loaded machine).
* **Paths hello never runs.** Template rendering (77 KB), cookies, session
  and encrypted cookies (71 KB), uploads (24 KB) and maintenance (18 KB)
  are linked into an app with no template, no cookie and no form. Flags
  like `RUSP_WEBSOCKETS=false` could fold them away: about 190 KB of
  hello's 2.15 MB.
* **Migrations in a read-only app.** The page app opens its database
  read-only, yet carries 328 KB of migration code (`Rusp.schema_rb` alone
  is 49 KB) because `db_tasks` is in the same binary. Moving the `db:*`
  commands to a separate build (or behind a flag for read-only apps) would
  remove it.
* **The routes DSL.** 107 KB of hello's routing code is the DSL and boot.
  It stays Ruby, because routes files are app code (constraint lambdas,
  conditionals, concerns), but it is boot-only. Typing its keyword
  arguments, or evaluating it when the app is built, would make it smaller.
* **Inertia in single-file builds (no cost, measured).** `rusp build
  examples/hello/app.rb` run from the repository root passes `-D
  RUSP_INERTIA=true`, because `inertia_used?` scans `lib/**/*.rb` of the
  current directory and finds `lib/rusp/controller/inertia.rb`. Built
  without it, hello is 2,575,112 bytes, the same to the byte: nothing
  reaches the Inertia code when no action renders it. The check is only
  misleading, not costly. (Since then Inertia has moved out of the core
  into gems/inertia_rails, loaded only when the Gemfile names
  inertia_rails: the switch and the scan are gone.)
* **Widening.** The polymorphic cold paths (297-381 KB) and the
  synthesized dispatchers (47-131 KB) shrink only when fewer values widen.
  Record (941-990 slots) and migrations (245-251) are where to look. The
  most widened names in page are `initialize` (100 slots), `[]=`/`[]`,
  `column`, `has_many`, `belongs_to`, `delete`, `set`, `where`, `select`,
  `render` and `as_json`.

## What must stay Ruby, and why

The boundary in the brief holds, with one refinement. The objects the app
holds stay Spinel objects even when C fills them: `Request`, `Response`,
`Params`, the controller and records. C can back them, but it cannot
replace them, because app code holds them, subclasses them, and passes
them to its own methods.

Each item below must stay Ruby because the app writes, subclasses,
overrides or calls it with its own objects. Spinel compiles the app and
the framework as one program, which is what makes those calls direct C
calls. If C called into Ruby instead, each call would be an `ffi_callback`
with no inlining and no typing of the app's values, and Spinel refuses
`offload:` in a program that has one.

* **Controllers and their callbacks.** `before_action :set_article, only:
  [:show, :update, :destroy]` runs an app method from the framework's
  chain, and `set_article` assigns `@article`, which the action and the
  view read as a typed ivar. `rescue_from`, `around_action`, `head
  :no_content` and `render json:, status: :created` belong here too. In C,
  each callback would be a call back into Ruby by name.
* **Models, callbacks and validations.** `belongs_to :user`, `has_many
  :messages`, `validates :title, presence: true`, `before_save`, a custom
  `validate :x` that calls `errors.add`, and `Room#latest_messages`, which
  returns a relation built from app code. The generated per-model files
  (`tmp/rusp/attributes.rb`) are where typed slots live. C stores rows, but
  only the per-model Ruby can turn a row into the app's object.
* **Views and helpers.** `<%= m.user.name %>` calls whatever the app's
  `User#name` is (an override, a delegate). `form_with` yields a builder
  to an app block, `link_to` takes a block, and app helper modules are
  mixed in. The escaping inside them is C already.
* **The routes, config and migrations DSLs.** `resources :articles do
  member { post :publish } end`, `constraints(->(req) { ... })`, `concern
  :commentable`, `config.x = ENV[...]`, and `create_table` blocks. They are
  evaluated once, so their cost is size, not time.
* **Record JSON with overrides.** `as_json` and `serializable_hash`
  overrides, `to_json_with(include: { author: { only: [:id, :name] } })`
  with app-chosen shapes. Move 6 streams only when there is no override.
* **`params` as the app sees it.** `params.require(:article).permit(...)`,
  `params[:page].to_i`, `params.to_h.merge(...)`. The decoding moves
  (move 2), but the object and its methods stay.

**The glue rule.** Glue between the DSL and C should be one Ruby method
per C entry point, taking typed locals (as `Parser#parse` passes `mf =
HttpGuard::MAX_FIELDS`, so Spinel hands C the buffer and not a copy) and
returning typed values. Today's glue that is too thick for that:

* `render`'s fourteen keyword parameters and its `**rest` Hash. `rusp
  build` already rewrites `render json: x` to `rusp_render_json(x)`; do
  the same for the other common forms.
* The `Params` wrapping layers (move 2).
* Generic class methods that Spinel specializes per subclass (move 1).

## Rules for writing C in Rusp

### Where it lives, and how it is called

* **One fragment per module, beside its Ruby.** It goes in an `ffi_source
  <<~C` heredoc inside the module that wraps it, followed by its
  `ffi_func` lines. Examples: `Rusp::Native` (syscalls),
  `Rusp::HttpGuard` (head parse), `Rusp::Escape` (in-place escaping),
  `SupervisionNative`. Exported functions are named `rusp_<area>_<verb>`,
  and everything else is `static`. A fragment declares what it calls,
  because Spinel's externs are private.
* **Types at the boundary.** Integers, counts and handles are `:long`.
  Bytes from Ruby are `:str` plus an explicit `:long` length, never
  `strlen`: `[:str, :long, :long]` is the buffer, offset and length
  (`rusp_head_parse`). Binary results are `:binstr`, with `sp_ffi_bin_len`
  set just before returning. Caller-owned byte buffers are `IO::Buffer` as
  `:ptr` (the read buffer, the event array), with the size passed
  separately.
* **Several results.** Return the main one, and expose the rest through a
  `*_res` or `*_info` getter (`rusp_b64_res`, `rusp_head_info`), or pack
  them into one `long` (`rusp_head_info` packs four 20-bit offsets).
* **Writing into a Ruby String in place.** Find the String that owns the
  bytes with `sp_str_fd_owner`, refuse frozen or shared ones
  (`sp_String_is_immutable`), grow it with `sp_fd_grow`, re-read `h->data`
  after every growth, and `sp_fd_publish` the new length (`escape.rb`).
  When C declines, it returns -1, and a Ruby fallback produces the same
  bytes.
* **The interpreter.** Wrap anything that touches Spinel's runtime in
  `#ifdef SP_RUNTIME_H`, with stand-ins that decline, and give the Ruby
  side a `Native::INTERPRETED` path. `rusp server` runs on Fluxpinel,
  whose FFI passes no buffers.
* **`blocking: true`** only for calls that can block (`rusp_wait`,
  `rusp_sv_sleep`, a SQLite step), never on the hot path's quick calls.
* **No callbacks into Ruby on a request path.** If C needs the app, the
  Ruby side calls C, then the app, then C again.

### Memory safety

* **Every read is bounded by a length that Ruby passed with the pointer.**
  At entry, check `0 <= off <= len` and `n >= 0`, and compare against the
  end pointer (`end = s + len`) before each dereference. No lengths are
  taken from the data without a cap: `MAX_FIELDS`, `MAX_CHUNK_LINE`, the
  header and body limits, and a `Content-Length` of more than 15
  significant digits is refused as 413 before it is converted.
* **Integer arithmetic on sizes is in `int64_t` or `size_t`, with overflow
  checked before allocating.** The 20-bit fields of `rusp_head_info` are
  checked against `0xFFFFF`, as `Parser#parse` does.
* **Fixed tables have explicit caps,** for example `rusp_wait` clamps
  `max` to 1,024. Never use a VLA or `alloca` sized by input.
* **Growth goes through the owner's allocator.** No pointer into a String
  or buffer survives a call that may grow it.
* **Errors are negative return codes,** which Ruby maps to statuses (-1
  more bytes needed, -2 malformed, -3 too many fields). C never raises
  and never aborts on input.

### Ownership across the FFI

* **Strings from Ruby are borrowed for the call.** C must not keep the
  pointer, because the GC frees the String once Ruby drops it (Spinel's
  FFI rule). To keep bytes, copy them into C-owned memory.
* **Strings to Ruby are copied.** `:str` and `:binstr` build a new String
  from C's bytes, so C may return a pointer into its own static or
  per-thread buffer. That buffer is valid until the next call on the same
  thread.
* **C-owned state is reached by a handle (`long`),** an index into a C
  table, freed by an explicit `rusp_*_free` (`rusp_rr_new`/`rusp_rr_free`,
  `rusp_sq_finalize`). Do not give Ruby raw pointers as `:ptr` when a
  handle will do. Nothing frees C memory for you.
* **State shared between processes is a fixed-layout `mmap`** created by
  the master before fork (telemetry slots, the supervisor tables, the rate
  limiter, cache generations), with sizes checked on attach.
* **Per-call result state is `_Thread_local`,** as in `base64.rb`,
  `secure_random.rb`, `bcrypt.rb` and `rsa.rb`. A process-wide `static`
  is only for configuration set at boot (`rusp_json_html_safe`). Finding:
  several fragments keep per-request state in plain statics that two
  event loops share under `RUSP_THREADS>1`:
  * `rusp_hp_info` (`security/http_guard.rb:96`) is written by
    `rusp_head_parse` and read back by `rusp_head_info`, so two loops
    parsing at once on two OS workers can read each other's request-line
    offsets;
  * telemetry's `tm_cur`, `tm_active` and `tm_t0`
    (`telemetry/native.rb:146-148`);
  * `rusp_waited_ns` (`server/native.rb:127`; its comment says "this
    thread").

  Threads are opt-in, and the default is one loop per process. All three
  are `_Thread_local` now (with the rest of telemetry's per-request trace
  state and its result buffer).

### Fuzzing and tests

* **Every C function that reads bytes from the network, a client, a
  database server or a file gets a target** in `test/fuzz/native.rb` and
  `test/fuzz/native_harness.c`. The harness extracts the fragment from its
  `.rb`, compiles it alone with ASan and UBSan, and copies every input
  into a heap buffer of exactly its size, so a one-byte over-read is
  caught. Inside the server, that over-read would land in a larger Spinel
  buffer and go unnoticed. Today's targets: `head`, `cable`, `ws`, `pg`, `params`, `route`,
  `mysql`, `escape`, `rsa` (and `test/fuzz/image.rb` for the image codec).
* **Each target checks results, not only crashes:**
  * against the Ruby or reference implementation it replaces (`head`
    against `rusp_head_valid`; `escape` against reference escapers);
  * for consistency on every prefix of the input (incremental parsing
    must agree with parsing the whole);
  * for round trips (unmasking twice restores the bytes).
* **The moves above add targets.** Move 2: `params-json` and
  `params-form`, differential against `Params.flatten_json`/`parse_query`
  on the same bytes, including deep nesting, huge numbers, invalid UTF-8
  and duplicate keys. Move 5: `route` (the trie on random paths against
  the Ruby matcher). Move 7: `parse` (the whole request parser against
  today's `Parser#parse`, including the pipelined, chunked and smuggling
  cases in `test/security`).
* **A move lands with its A/B:** worker instructions per request (median
  of 5 × 1,000), objects per request from the allocation report, and the
  binary size from `rusp build`, all on the routes above. The suites must
  stay green, and when the interpreter path exists,
  `Native::INTERPRETED` must give the same results.
