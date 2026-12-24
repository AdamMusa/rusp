# Native audit: "Facet is all C via Spinel"

What each part of Facet compiles to, how it reaches the OS, what it needs
at run time besides the one binary, how much of it Spinel had to box
(`spinel -S --warn-widen`), and whether it is on a request path. Measured
on 2026-12-23 against Spinel `SPINEL_VERSION`, macOS arm64.

## Summary

* **The shipped app is one Spinel-compiled executable.** `otool -L` on
  `examples/notes/bin/notes`, `examples/chat/bin/chat`,
  `examples/page/bin/page` and `bench/crud-facet/bin/crud-facet` lists only
  `/usr/lib/libSystem.B.dylib`. SQLite is compiled in (static
  `build/sqlite/libfacet_sqlite3.a`); TLS, X.509, X25519, AES-GCM,
  SHA-*, HMAC, bcrypt, JSON, Base64, PostgreSQL/MySQL wire protocols and
  now the image codec are Facet's own Ruby or C fragments.
* **Templates, routes' controllers, i18n YAML, assets, credentials and
  attachments are compiled at build time** (`facet build` writes
  `build/views.rb`, `dispatch.rb`, `locales.rb`, `assets.rb`,
  `credentials.rb`, `attachments.rb`, which Spinel compiles with the app).
  YAML is parsed only by the CLI. Routes are a DSL that the compiled
  binary evaluates once at boot into typed tables (static Hash + segment
  trie); request matching never parses a pattern.
* **What was not native before this audit, and is now:**
  * image variants ran `vipsthumbnail` / `magick` / `convert` / `sips`
    found on `PATH` (`system`, `ENV["PATH"]`): now `Facet::Image`, C in
    `ffi_source` (PNG/JPEG/GIF/lossless-WebP decode and encode, resize);
  * Base64 and HMAC were Ruby byte loops (HMAC built 128 one-byte Strings
    per call): now C;
  * GHASH (every encrypted session read/write) was a 128-step bit loop:
    now carry-less multiplication (PMULL on arm64);
  * `Facet.escape_html`, `Record.underscore`, I18n `%{}` interpolation,
    the form builder's ids and cookie escaping ran the regexp VM (Spinel's
    regexps are a backtracking bytecode interpreter, and a method that
    uses one pushes a match-state frame on every call): now byte scans or
    the C escaper.
* **Still outside "one native binary"** (all development/tooling, none in
  the shipped app's request path): the CLI drives external `spinel`/`cc`
  (it is a compiler driver) and `sh vendor/sqlite/build.sh`;
  `facet server` runs the app on Fluxpinel (Spinel's interpreter) when it
  is installed, for sub-second reloads; `credentials:edit` runs `$EDITOR`.
  In the app binary: `exec` of itself (`$0`) to resize the runtime and for
  SIGHUP reload, `system(bin, "--check")` of itself before a reload
  (`lib/facet/server/server.rb:1347`, network agent), and the
  system CA bundle read for outbound TLS (`lib/facet/net/x509.rb:841`).

## Run-time dependencies of the app binary

| Kind | Before | After |
|---|---|---|
| Shared libraries (`otool -L`) | libSystem only | libSystem only |
| External commands | `vipsthumbnail`/`magick`/`convert`/`sips` via `system` + `ENV["PATH"]` scan (`storage.rb:206-294`) | none |
| Self re-exec | `exec([$0,$0])` (`facet.rb:164`, `server.rb:1357,1377`), `system(bin,"--check")` (`server.rb:1347`) | unchanged (own binary; `server.rb:1367,1377` run the interpreter only when `FACET_INTERPRETER` is set by `facet server`) |
| Imported process symbols (`nm -u`) | `_execvp _fork _popen _getenv` | same (from the self re-exec/`system` above, Spinel's `Kernel#system`) |
| Data files read at run time | `config/master.key` (or `FACET_MASTER_KEY`), `.env` (dev), the OS CA bundle or `SSL_CERT_FILE` (outbound TLS only), the SQLite database, `storage/` | unchanged (all are data or secrets, not code) |

## The CLI

`cli/build.sh` compiles `cli/facet.rb` with Spinel into `bin/facet`
(`otool -L`: libSystem only; its one package, `yaml`, is compiled in).
CRuby is not needed to build or run apps (CRuby runs only Facet's own test
drivers under `test/`). What it executes, and why it stays:

| Call | Where | Why it stays |
|---|---|---|
| `spinel APP -o OUT [--link lib] [--incremental]` | `cli/facet.rb:4061-4078` | Spinel is the compiler; Facet is "Ruby compiled by Spinel" |
| `sh vendor/sqlite/build.sh` (runs `cc` once) | `cli/facet.rb:4084`, `4783` | builds the vendored SQLite archive once per checkout |
| `IO.popen([spinel, "-v"])` | `cli/facet.rb:4054` | version check |
| `$EDITOR` | `cli/facet.rb:4654` | `credentials:edit` |
| the app binary (`exec`, `Process.spawn`) | `cli/facet.rb:4313, 4361, 4859, 4865` | `facet routes/db:*/runner/server` run the compiled app |
| Fluxpinel (`Process.spawn(interp, main)`) | `cli/facet.rb:4775-4826` | development only: `facet server` interprets the app for instant reloads when Fluxpinel exists, else recompiles (`--incremental`). `facet build` always compiles. The framework's C fragments keep a `Native::INTERPRETED` fallback for this mode. |

## Ruby stdlib and Spinel builtins used by the app

| Piece | Becomes | Notes |
|---|---|---|
| String/Array/Hash/Integer/Float/Time/Struct | Spinel's compiled C runtime | typed where inference holds; see widening below |
| `Regexp` | mruby-regexp: patterns compiled at startup, **matched by a bytecode VM**, plus a match-state frame per call in any method that uses one | the slow path; removed from the hot paths in my areas (list below); record hot paths still have some (findings) |
| `IO::Buffer` (`require "io/buffer"`) | Spinel package compiled in | FFI byte buffers (sockets, AES-GCM, bcrypt, cable) |
| `File`, `Dir`, `ENV`, `Process.fork/wait2/kill`, `exec`, `system` | Spinel runtime C over libc | |
| `Thread`, `Mutex` | Spinel threaded runtime | only with `facet/threads` (`FACET_THREADS>1`) |
| `JSON`, `Base64`, `Digest`, `SecureRandom` | Facet's own (`lib/facet/support/json.rb`, `crypto/*`) | JSON parse/generate is typed Ruby with C escapers; Base64, digests, HMAC, random are C |
| OpenSSL, zlib, ImageMagick, libvips | not used | |

## Per component

Columns: **Compiled** (by Spinel? how) · **OS access** · **Run-time deps**
· **Widened** (warnings from `spinel -S --warn-widen` on
`examples/notes` / `examples/chat` / `bench/crud-facet` /
`examples/page`, before -> after this branch) · **Hot path**.

| Component / file | Compiled | OS access | Run-time deps | Widened (notes/chat/crud/page) | Hot path |
|---|---|---|---|---|---|
| `lib/facet.rb` | Spinel | `exec` self, `Process.fork` (DB setup child) | none | 6/6/6/6 | boot only |
| **routing** `routing/router.rb` | Spinel; DSL evaluated once at boot into typed tables | none | none | 38/37/37/28 (all DSL/boot: `get`/`resources`/`map`/`add` args, `Inflect`) | match: typed `Hash[String,Integer]` + trie, `Native.facet_bytes_eq` FFI, no regexp; 1.1% of page CPU |
| **controller** `controller/controller.rb` | Spinel; actions dispatched by generated `case` (`build/dispatch.rb`) | `File` (send_file) | none | 155/151/139/137 (render/redirect_to/head kwargs, callbacks DSL, link_to) | per request; `escape_html` now regexp-free |
| `controller/web.rb` (cookies, session, flash, CSRF, cache) | Spinel | none | none | ~70 of the above (jar `[]`/`[]=`/`set` names: String or Symbol) | per request; HMAC/Base64/GCM now C; cookie escape regexp-free |
| `controller/app.rb`, `api.rb`, `policy.rb`, `tokens.rb` | Spinel | none | none | small (boot) | per request (app.rb dispatch) |
| `controller/uploads.rb` | Spinel | `File` (temp files) | none | 3 | multipart requests |
| **crypto** `base64.rb` | Spinel + **C `ffi_source`** (was Ruby loops) | none | none | 0 | session/CSRF/signed values |
| `digest.rb` | Spinel + C (CommonCrypto on macOS, portable C elsewhere); HMAC now C | none | none | 0 | ETags, HMAC, WS accept |
| `aes_gcm.rb` | Spinel + C (CommonCrypto AES; GHASH now PMULL / ctmul) | none | none | 0 | every encrypted session |
| `bcrypt.rb`, `secure_random.rb` | Spinel + C (`arc4random_buf` / `getrandom`) | libc | none | 0/3 | login, tokens |
| `credentials.rb` | Spinel; blob embedded at build, decrypted at boot | `File` (master.key) | the key | 0 | boot |
| **jobs** `jobs.rb`, `scheduler.rb` | Spinel; job classes dispatched by generated code | SQLite (compiled in) | none | 62/59/59/59 (perform args, schedule DSL) | job runner process; JSON args (data) |
| **mailer** `mailer.rb` | Spinel; templates compiled | SMTP over `net/socket` FFI, `File` (dev .eml) | SMTP server (config) | 50/40/40/40 | jobs, not requests |
| **storage** `storage.rb` | Spinel | `File` | none (**was**: vips/magick/sips on PATH) | 0 (`image.rb`: 0) | blob serving, variants |
| `storage/image.rb` (new) | Spinel + C `ffi_source` | none | none | 0 | first request of each variant |
| **telemetry** `native.rb`, `telemetry.rb`, dashboard, otlp | Spinel + C (shared memory, counters) | `mmap` via FFI | collector (optional) | 13/13/13/13 | per request when enabled |
| **support** json, logging, events, notifications, cache_store, core_ext | Spinel; JSON escaping via C | `File` (.env at boot) | none | 21/21/21/21 | JSON bodies, logging |
| **admin** | Spinel; views compiled | none | none | (only with `generate admin`) | admin requests |
| **view** `helpers.rb` | Spinel | `File.extname` only | none | 117/96/96/96 (helpers take String/Symbol/Record/Hash) | per render; tag attrs skip empty options |
| `form_builder.rb` | Spinel | none | none | 32/25/25/25 | per form render; ids precomputed |
| `i18n.rb` | Spinel; YAML flattened into a compiled table | none | none | 12/12/12/12 | `t()` per call; interpolation regexp-free |
| `turbo.rb`, `live.rb` | Spinel | none | none | 33/33/33/28, 18/18/18/18 | streams, live views |
| `escape.rb` (audit only) | Spinel + C (NEON/SSE2 escapers writing into the buffer) | none | none | 2/1/2/3 | every `<%= %>` |
| **record** (audit only) | Spinel + C (SQLite FFI, typed slots) | SQLite compiled in; PG/MySQL over sockets | DB server for PG/MySQL | 1248/1318/1341/1290 | dominant: 60-70% of page CPU |
| **server** (audit only) | Spinel + C (kqueue/epoll, accept, read/write, HTTP head scan) | FFI | none | 57/59/57/52 | every request |
| **net** socket/tls/x509/x25519/http_client (audit only) | Spinel (+ socket FFI) | FFI | CA bundle for outbound TLS | 40/40/40/40 | outbound only |
| **cable** (audit only) | Spinel + C (ring buffers, frames) | FFI | none | 25/26/25/25 | WebSockets |
| Spinel builtins (`enumerable.rb`, `io/buffer`) | Spinel | | | 72/75/74/74 | |
| **Total** | | | | 2047/2096/2089/2036 before; after this branch notes 2043, chat 2092, page 2032 | |

After this branch (release builds, same apps): controller 155/151/-/137 ->
154/150/-/136, record 1248/1318/-/1290 -> 1245/1315/-/1287 (callers of
the now typed `underscore`/`humanize`), crypto 0-3 unchanged (the new C
paths add none), storage/image 0. The other groups are unchanged. The
widened values removed from the measured request paths were the expensive
ones (see "What remains").

## Hot-path profile (where the CPU goes)

`examples/page` GET /rooms/1 (a page of 50 messages with their authors),
one worker, `sample` on a `--profile` build: Spinel runtime 31% (GC,
allocation, boxed dispatch), libsystem 19%, SQLite 16%, record 13%, view
escape 9%, router 1.1%, controller 0.9%. My areas are small there.

`examples/notes` GET /notes/new (layout + form partial, encrypted session
cookie): before this branch the form partial was 60% of the busy CPU,
session decryption 21% (GHASH alone 7%), `tag_attributes` boxing 15%,
I18n interpolation 9%, regexp VM 5%. After: see the A/B table.

## Changes on this branch (each a commit with its numbers)

| Commit | Change | A/B (CPU us/req, median of 6 interleaved 3 s cells, `bench/lock.sh`) |
|---|---|---|
| Image variants in the binary | `Facet::Image` replaces `system()` of vips/magick/convert/sips | variant made in 27-96 ms CPU vs 51-497 ms for the tools; cached hits unchanged |
| Base64 and HMAC in C | session/CSRF/signed values | notes /notes/new: new session 34.0 -> 31.5 (-7.4%); replayed cookie 30.1 -> 28.6 (-5.0%) |
| GHASH carry-less | encrypted session read/write | 28.2 -> 26.9 (-4.6%) |
| Form rendering without the regexp VM | underscore, interpolate, form ids, empty attrs, humanize cache | 27.7 -> 25.5 (-7.9%) |
| `escape_html` via the C escaper | every helper | 25.0 -> 24.0 (-4.0%) |
| Helpers skip empty `tag_attributes` | layout/form helpers | 24.1 -> 23.4 (-2.9%) |
| Cookie escape byte scan | every Set-Cookie | new session each request: 25.9 -> 24.2 (-6.6%) |
| Dates without the regexp VM | `l()`, `to_time`, `time_ago_in_words` | examples/ui /i18n: 42.2 -> 40.8 (-3.3%) |

Unless noted, the A/B is `examples/notes` GET /notes/new with a replayed
session cookie (64 connections, pipeline 8). Cumulative on that request
the branch takes it from 30.1 to about 23.4 us/req. The page benchmark
(`examples/page` /rooms/1, `scratchpad/mem/ab.rb`), whose path none of
these touch, is unchanged: 88.6 -> 88.7 us/req.

## Findings for the other areas (audit only, not changed here)

Sample counts are from `sample` on `--profile` builds (one worker):
`examples/page` /rooms/1 (2344 busy samples) and `examples/notes`
/notes/new with a session cookie (about 1250 busy samples).

**Record** (ActiveRecord agent)

1. `record/associations.rb:1725-1726`: in the per-row loop of a joined
   load, `g = segs[i]` is boxed, so `g.read(st)` and `g.assoc_name` are
   dispatched at run time over every class with a `read`/`assoc_name`
   (`IO::Buffer`, `MemoryCache`, `JoinSeg`, `File`; the generated C even
   tests `g == File`). Cause: `record/adapters/sqlite.rb:266`
   `@join_segs: Array[JoinSeg]` is not applied ("stays a boxed array": a
   use outside the unboxed-array set). Fix: keep that ivar to the
   supported operations (or copy into a local typed `Array[JoinSeg]`), so
   the loop calls `sp_JoinSeg_read` directly. Gain: the dispatch per joined
   row per association.
2. `record/associations.rb:150` `JoinSeg#read` and `record/base.rb:1686`
   `Record#read_attribute` push and pop a regexp match-state frame on
   every call (`sp_re_frame_push` / `sp_re_save_into` / `sp_re_frame_pop`
   in their generated C; 47 samples, 2% of the page benchmark): a callee
   inlined into them uses a regexp. Fix: move that regexp branch into an
   out-of-line method or replace it by a byte scan (as done here for
   `escape_html`).
3. `record/base.rb:1100` `Record.id_value`: `s.match?(/\A-?\d+/)` runs the
   regexp VM on every `find(params[:id])` (16 samples, 0.7% of page).
   Fix: check an optional "-" and a digit with `getbyte`.
4. Inline RBS not applied (reported by Spinel): `record/base.rb:1087`
   `find_one`, `:1136` `load_rows_with`, `:1539` `read_slot` (overridden
   with another return representation); boxed arrays
   `record/validations.rb:77` `Errors@list`, `record/associations.rb:44`
   `JoinSeg@found`, `record/json.rb:69` `JsonPlan@includes`.
5. Record accounts for 1248-1341 of the ~2050 widened values per app.

**Server** (network agent)

1. `server/request.rb:299-327` `Request#headers` / `#[]`: the first header
   lookup splits, downcases and strips every header into a Hash (3+
   Strings per header): 55 samples, 4.4% of the notes request (cookies,
   content type, Sec-Fetch-Site, Origin all go through it). Fix: look a
   name up in the raw head bytes in C (the telemetry fragment already has a
   header scanner, `telemetry/native.rb:490`), materializing only what is
   asked.
2. `server/params.rb:130` `Params.key_s` (`#: (untyped) -> String`):
   `sp_rbs_need_cls` per call (20 samples, 1.6% of notes, via
   `Session#[]`). Fix: answer a String argument before the Symbol test or
   give String callers a typed variant.
3. `server/server.rb:1347,1357,1367,1377`: the SIGHUP reload runs
   `system(bin, "--check")` and `exec` of the binary itself, and with
   `FACET_INTERPRETER` the interpreter. Not external code, but it is the
   only `system` left in an app binary (imports `_popen`/`_execvp`). A
   `posix_spawn` through FFI would drop the shell-free `Kernel#system`
   path; low priority.

**`view/escape.rb`**: already C with NEON/SSE2 scans. `out_into` is
deliberately untyped (one type test per `<%= %>`). `Escape.html` copies the
unescaped prefix and the rest as two `byteslice`s before appending; an
offset into the source would save one allocation per escaped value.

**Cable, net**: not on the measured request paths. `net/x509.rb:841`
reads the OS CA bundle (`SSL_CERT_FILE`) at run time for outbound TLS;
TLS/X25519/X.509 are Facet's own Ruby compiled by Spinel.

**Spinel runtime** (for upstream; Spinel was not modified): every
collection marks the whole interned-literal table (`sp_fstr_mark`, called
from `sp_re_mark_globals`): 124 samples, 8% of the notes request, and 3%
of the page. Facet adds nothing to that table at run time; the cost is
the program's frozen literals, seeded on the first `Symbol#to_s`/`-@`.

**Latent bug kept as is** (security/features agents): the cookie-value
regexp in `controller/web.rb` (`Cookies.escape_bytes`) contains `#$&`,
which Ruby reads as interpolation of `$&`, so `#`, `$` and `&` are
percent-encoded although the class meant to allow them. Harmless (they
decode back); behaviour preserved by the fast path.

## What remains in my areas, and why

* **Widening.** Most of the ~430 widened values in my components are DSL
  and boot-time arguments (`get/resources/match`, `before_action`,
  `rescue_from`, `render`/`redirect_to` keyword options, cookie/session
  names that may be a String or a Symbol, helper arguments that may be a
  String, Symbol, Record or Hash). Pinning them would change the public
  API; the profiles show them below 1% each (router 1.1%, controller 0.9%
  of the page benchmark). The ones that cost time on the measured paths
  were removed (boxed `match?` in `escape_html`, the option-Hash
  conversions of `tag_attributes`, `secure_compare`/`hmac_sha256_hex`).
* **Controller construction** (`controller/app.rb:296`,
  `route.controller_class.facet_build`): allocating the controller object
  is 5.6% of the notes request. Pooling controllers would risk state
  leaking between requests; left.
* **`Facet.secret`** reads `ENV` on every encrypt/decrypt (`getenv`, 1.3%
  of notes); caching it would change behaviour for apps that set
  `SECRET_KEY_BASE` after boot; left.
* **JSON parser** (`support/json.rb`) is typed Ruby over `getbyte` (strings
  with no escapes are one `byteslice`); a C string scanner would save well
  under 1% of a JSON request. Left.
* **CLI**: Spinel-compiled; it must run `spinel`/`cc` (it is the compiler
  driver) and `sh vendor/sqlite/build.sh` (also used by the bootstrap
  `cli/build.sh`). `facet server` prefers Fluxpinel for instant reloads;
  the release binary never runs on it.
