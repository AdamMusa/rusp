# Security

Rusp implements in Ruby (compiled to C by Spinel) much that other
frameworks take from libraries: the HTTP/1.1 and WebSocket servers, JSON,
AES-GCM, bcrypt, SHA-2, X25519, P-256, a TLS 1.3/1.2 client with X.509 verification,
the PostgreSQL and MySQL wire protocols. This page is the threat model, the
secure defaults, and how each class of attack is handled. Regression tests
for every fix are in `test/security_feature_test.rb` (black box, against
`test/security/app.rb`) and `test/unit/security_test.rb`.

## Threat model

**Assets**: the users' sessions and accounts, the application's data (its
database), its secrets (`SECRET_KEY_BASE`, the credentials master key,
database and SMTP passwords), and the availability of the service.

**Attackers**, from most to least likely:

1. *Anonymous remote clients* who send arbitrary bytes to the HTTP and
   WebSocket port: malformed or hostile requests, floods, slow clients.
2. *Hostile web pages* visited by a logged-in user (CSRF, cross-site
   WebSocket hijacking, clickjacking, XS-leaks, CORS abuse).
3. *Authenticated users* who try to reach other users' data or escalate
   (mass assignment, IDOR through unscoped queries, injection through
   parameters that reach SQL, HTML or headers).
4. *Network attackers* between the app and the services it calls
   (database, SMTP, outbound HTTPS): downgrade, credential theft,
   truncation. Between the browser and the app TLS is a reverse proxy's
   job; Rusp must then trust only that proxy.
5. *Hostile upstream servers*: a URL the app fetches, a compromised
   database or mail server answering with crafted protocol messages.

**Out of scope**: an attacker with code execution on the host or write
access to the binary, its configuration or its environment; side channels
on shared hardware beyond constant-time comparison of secrets (the
portable AES fallback used off macOS is table based).

**Trust boundaries**: the listening socket (everything that crosses it is
hostile), the reverse proxy (trusted only with `RUSP_TRUST_PROXY=1`),
outbound sockets (hostile), the C fragments (`ffi_source`), which are
memory-unsafe and must check every length they are given.

## Secure defaults

| Area | Default |
|---|---|
| Secrets | `SECRET_KEY_BASE`, else `credentials[:secret_key_base]`; no public fallback outside `RUSP_ENV=test` (see below) |
| Sessions | AES-256-GCM encrypted cookie, HttpOnly, SameSite=Lax, key from HKDF-SHA256, cookie name bound as associated data; Secure with `RUSP_FORCE_SSL=1` |
| Signed cookies | HMAC over `name=value` with a derived key |
| CSRF | on for every controller (`skip_forgery_protection` for token APIs); WebSocket Origin checked |
| Strong parameters | mass assignment needs `permit`; `to_h` of unpermitted params raises |
| Headers | nosniff, X-Frame-Options SAMEORIGIN, strict-origin-when-cross-origin, baseline CSP, Permissions-Policy; HSTS with `RUSP_FORCE_SSL=1` |
| Request limits | 32 KB head, 100 fields, 8 MB body, 1000 params, 10000 JSON members, 30 s to send a head, then 1 KB/s on average for the body, 1 MiB WebSocket messages, 100 subscriptions per socket |
| JSON | HTML-safe (`< > &` U+2028/2029 escaped), 4300-character numbers, depth 100 |
| SQL | values bound; `order`/`pluck` take column names; one statement per query |
| Redirects | `redirect_to` refuses other hosts unless `allow_other_host: true` |
| Errors | `text/plain` messages, no backtraces outside development; secrets filtered from logs |
| Admin, dashboard, job monitor | locked unless credentials are configured (development excepted) |
| Outbound HTTP | TLS verified, no https->http redirects, `public_only` SSRF guard available |
| Database clients | no cleartext or unauthenticated-key password exchange over TCP without opt-in |

## Classes of attack and how they are handled

### Secrets and key derivation

`Rusp.secret` is `SECRET_KEY_BASE` (or `RUSP_SECRET`), else
`credentials[:secret_key_base]`. Without either:

* `RUSP_ENV=test`: a fixed test secret.
* `RUSP_ENV=development`: a random secret kept in
  `tmp/development_secret.txt` (mode 600).
* anything else, an unset `RUSP_ENV` included: the server refuses to
  start (exit status 78, with the message saying how to set one), as
  Rails raises. Before, it made a random secret per boot and logged a
  warning, so every restart silently logged users out and invalidated
  signed URLs. `SECRET_KEY_BASE_DUMMY=1` keeps that behavior for CI and
  benchmarks; `db:` commands and `export` still run without a secret.
  (Earlier versions used the public development secret whenever
  `RUSP_ENV` was not exactly `production`, so a binary started without
  it had forgeable sessions.) A `SECRET_KEY_BASE` shorter than 32 bytes
  is logged as a warning.

### HTTP request parsing (smuggling, limits)

The parser (`lib/rusp/server/request.rb`) frames a request from
Content-Length or chunked Transfer-Encoding only, and refuses what a
proxy in front could read differently:

* both framings, conflicting Content-Lengths, a non-digit Content-Length,
  whitespace before the colon of a framing field, any coding but
  `chunked` (501), a chunk size line over 4 KB, chunk data not followed
  by CRLF, more hex digits than any body limit (413);
* since this audit, the whole head goes through `Rusp::HttpGuard`
  (`lib/rusp/security/http_guard.rb`, one pass of C): a bare LF or bare
  CR, obs-fold (a line starting with SP/HTAB), NUL or other control bytes
  (HTAB is allowed in values), a field line that is not `token ":" value`,
  and control bytes in the request line are a 400; more than
  `RUSP_MAX_HEADER_FIELDS` (100) field lines a 431. Before, a bare LF
  inside a value kept a second field hidden from Rusp but visible to a
  LF-tolerant proxy, and reached `request.headers` (and anything echoing
  it);
* an HTTP/1.1 request without a `Host` field, and any request with more
  than one, is a 400 (RFC 9112 3.2; the same pass counts the Host lines).
  Two Host fields are a classic way to make a proxy and the app disagree
  on which virtual host a request is for. `RUSP_REQUIRE_HOST=0` accepts a
  missing one, for old clients and hand-written probes.

Limits: `RUSP_MAX_HEADER_BYTES` (32 KB, 431), `RUSP_MAX_BODY_BYTES`
(8 MB, 413), `RUSP_HEADER_TIMEOUT_MS` (10 s of silence),
`RUSP_HEADER_TOTAL_MS` (30 s: a head must be complete this long after
its first byte -- slowloris used to keep a connection forever with one
byte every few seconds), `RUSP_KEEPALIVE_TIMEOUT_MS`,
`RUSP_WRITE_TIMEOUT_MS`, `RUSP_MAX_CONNECTIONS` per event loop.

### Response splitting and header injection

`Response#write_to` drops (and logs) any header field whose name is not a
token or whose value holds CR, LF or NUL, any such `Set-Cookie` line, and
writes `application/octet-stream` for such a Content-Type. Before, a
`redirect_to params[:return_to]` with `%0D%0A` (it passed the same-host
check, starting with `/`), an echoed header, or an uploaded file's
Content-Type could add header lines or end the head. A multipart part's
Content-Type is kept only when it is a plain media type
(`Multipart.media_type?`), since storage serves it back.

### WebSockets (cable)

* **Origin** (cross-site WebSocket hijacking): the handshake is refused
  with 403 when the browser's `Origin` is not the request's own scheme and
  host, an origin in `RUSP_CABLE_ORIGINS` / `Rusp.cable_allowed_origins`,
  or one of an explicit CORS allow-list. No `Origin` (a non-browser client)
  is allowed; `Origin: null` is not. Before this audit any page could open
  the cable with the visitor's cookies (`lib/rusp/security/origin.rb`).
  The scheme was ignored until a later audit, so a page on `http://host`
  -- which a network attacker can write -- passed for the origin of the
  HTTPS app on `host`: the request's scheme is https when TLS is
  terminated in front of the app (`RUSP_FORCE_SSL=1`) or X-Forwarded-Proto
  says so (its first value; a browser cannot set that header on a
  WebSocket, so this check does not need `RUSP_TRUST_PROXY`), and the
  Origin's scheme must match it. Behind a proxy that terminates TLS and
  sends no X-Forwarded-Proto, set `RUSP_FORCE_SSL=1` (or list the origin).
  The handshake an app with no `connect` gets in C (`WsNative.rusp_ws_hs`)
  answers only a request with no Origin, an empty one, or one naming the
  request's own scheme and Host (any, with `RUSP_CABLE_ORIGINS=*`); any other Origin,
  and any request it does not take whole -- field lines as strict as
  `HttpGuard`'s, every handshake header once, no body framing, nothing
  pipelined behind it -- goes to the Ruby path, which applies the full
  check and answers the 403 or 400. It has a fuzz target of its own
  (`ruby test/fuzz/native.rb wshs`).
* Frames: clients must mask; RSV bits refused (no extension is
  negotiated, so no permessage-deflate and no compression bombs); control
  frames are at most 125 bytes and never fragmented; a new data frame
  inside a fragmented message, or a continuation of nothing, is a 1002;
  messages are capped at 1 MiB (frame and reassembled, 1009); text that
  is not UTF-8 is a 1007 on the generic path. A close frame carries
  nothing, or a code an endpoint may send (1000-1003, 1007-1014,
  3000-4999) and a UTF-8 reason, and is answered with that code; any
  other close (one byte, 1004-1006, 1015, a reserved or out-of-range code)
  is a 1002 and a reason that is not UTF-8 a 1007 (RFC 6455 7.4). They
  were echoed back until a later audit.
* Idle sockets (`RUSP_WS_IDLE_TIMEOUT_MS`): silent for half the timeout, a
  socket gets a protocol ping; it is closed only once it was pinged and
  stayed silent past the whole timeout (a loop that visited it late used
  to close it unasked), and the loop looks at its sockets four times
  within a short timeout.
* Slow consumers: a socket whose queue passes 8 MB, or that does not drain
  for `RUSP_WRITE_TIMEOUT_MS`, is closed (also bounds ping floods: each
  ping's pong is queued like any frame).
* Subscriptions: at most `RUSP_CABLE_MAX_SUBSCRIPTIONS` (100) per
  connection and identifiers of at most 4 KB (a client sending endless
  distinct identifiers grew memory without bound).
* Authorization: `connect` (reject_unauthorized_connection) and each
  channel's `subscribed` (reject) decide; actions are only the channel's
  public methods (generated `case`, no `send`).

### CORS

`Rusp.cors origins: "*", credentials: true` raises at boot: it would
reflect any Origin with `Access-Control-Allow-Credentials` and let every
site read logged-in responses (rack-cors refuses the same pair). A `"*"`
list answers `Access-Control-Allow-Origin: *`, never the reflected Origin.

### Client IP behind a proxy

With `RUSP_TRUST_PROXY=1`, `request.remote_ip` is the `X-Forwarded-For`
entry the trusted proxy appended -- the last one, or the
`RUSP_PROXY_HOPS`-th from the end behind several proxies. It used to be
the first entry, which the client writes itself, so anyone could choose
their address and step around `rate_limit`.

### Denial of service in the parsers

* **JSON numbers**: a number token over 4300 characters is a parse error
  (`JSON::MAX_NUMBER_LENGTH`). Bignum accumulation is quadratic in the
  digit count: one 8 MB body of digits held a worker for minutes.
* **Hash flooding**: Spinel's String hash is fast but not seeded, and its
  tables probe linearly, so keys that collide are cheap to compute offline
  and each costs a walk of the whole cluster. Every place request data
  becomes a Hash is bounded: `RUSP_MAX_PARAMS` (1000) parameters per
  request (query + form or JSON body), JSON from
  clients (`JSON.parse_untrusted`: request bodies, WebSocket commands) at
  most 1000 members per object and `RUSP_MAX_JSON_KEYS` (10000) in all,
  100 header fields, 256 cookies, 128 multipart parts; the WebSocket fast
  path hands messages with many keys to the limited generic path. Over a
  limit: 400 (431 for header fields, 413 for parts).
* **JSON null from a URL**: `params[:x]` is nil for a JSON `null`, kept
  internally as the marker `"\0null"`. A query or form value that decodes
  to exactly that (`?t=%00null`) used to read as nil too, so
  `find_by(token: params[:t])` matched rows whose token IS NULL; such
  values now stay text.

### Mass assignment (strong parameters)

`Params` carries a permitted flag, set by `permit` (and `permit!`).
`assign_attributes` (so `new`, `create`, `update`) raises
`Rusp::ForbiddenAttributesError` (a 400) for a `Params` that was not
permitted. Before this audit `Model.new(params.require(:user))` assigned
every field the client sent -- `admin`, `id`, the STI `type`.

### CSRF

On by default for every controller since this audit (it used to need
`protect_from_forgery`); APIs that
authenticate with tokens say `skip_forgery_protection`. Strategies:
`:token` (default: the session's token in `authenticity_token` or
`X-CSRF-Token`, compared in constant time), `:header_only` (Sec-Fetch-Site,
else Origin = Host), `:header_or_legacy_token`. Cross-site WebSockets are
handled by the Origin check above.

### Mail

`Rusp::Message` refuses (ArgumentError) a From, To, Cc, Bcc, Reply-To,
Subject or content type holding CR, LF or NUL, and malformed `Name <addr>`
forms; the SMTP envelope uses the bare address; attachment names and
types lose quotes, backslashes and line breaks. Before, `mail(to:
params[:email])` could inject SMTP commands (more recipients, a whole
DATA block) and a subject could inject headers or replace the body.
With `SMTP_USER` set, the mailer refuses to authenticate unless the
session is TLS (`SMTP_TLS=auto` used to fall back to plaintext AUTH when a
man in the middle stripped STARTTLS); `SMTP_TLS=off` opts out.

### Outbound HTTP (Rusp::HTTP) and SSRF

* Chunk sizes are strict hex (a negative size, which `to_i(16)` accepted,
  walked the parser backwards forever: a hostile server hung the worker);
  a chunked body must end with its last chunk, else it is an error.
* The response head is capped at 64 KB and the body at
  `RUSP_HTTP_MAX_BODY` (64 MB); the head and chunk scans resume where
  they stopped instead of rescanning the buffer on every read.
* URLs with control characters (CR/LF would split the request line) or a
  backslash, userinfo (`http://evil.com:x@allowed.com/` connected to
  evil.com while `URI` saw allowed.com) or a malformed authority are
  refused. Redirects from https to http are refused; Authorization and
  Cookie are dropped when the scheme, host or port changes.
* `Rusp::HTTP.public_only = true` (or `RUSP_HTTP_PUBLIC_ONLY=1`)
  refuses loopback, private, link-local (cloud metadata), CGNAT,
  multicast and unspecified peers, checked on the connected socket (so
  every redirect and DNS answer is covered). Use it when fetching URLs
  users supply. It is off by default because apps talk to local services.

### Slowly sent bodies (CPU amplification)

A partial request now grows in place (`c.inbuf << chunk`) instead of
being copied whole on every read, and the chunked decoder resumes where
it stopped when the same buffer grows. Measured on one connection, 8 MB
sent in 100-byte writes cost the server 23 s of CPU before (quadratic),
1.8 s after; a 4 MB chunked body in 100-byte chunks 0.9 s (it was
re-walked from the first chunk on every read).

### Cost on the hot path

Measured with the interleaved A/B harness (CPU µs per request, loadgen
`-c 64 -p 16`, base commit vs this branch, under `bench/lock.sh`):
`examples/hello` `/` 1.481 -> 1.507 µs (+0.03 µs, inside the run-to-run
spread); `examples/page` `/rooms/1` 93.4 -> 94.8 µs (inside the spread).
`rusp_head_valid` itself costs ~33 ns for loadgen's 70-byte head (eight
bytes at a time over values). With every fix of this audit in, including
the two default headers (CSP, Permissions-Policy: ~120 more bytes per
response): `examples/hello` 1.458 -> 1.538 µs (+0.08 µs, the header
bytes, on an endpoint that does nothing else) and `examples/page`
89.26 -> 89.22 µs (no difference). `Rusp.security_headers
"Content-Security-Policy" => nil, "Permissions-Policy" => nil` drops them
for an API that wants the bytes back.

Where the remaining cost is (instructions and cycles retired per request,
one worker, `proc_pid_rusage`, interleaved; instructions are stable on a
loaded machine where CPU time is not):

* The default headers are one precomputed byte block
  (`$rusp_security_headers`), appended once when the action sets no field
  of its own, rebuilt only when `Rusp.security_headers` or the CSP DSL
  changes it. Turning them off (`RUSP_SECURITY_HEADERS=0`) saves 115
  instructions / ~29 cycles on hello (9,491 -> 9,376): the bytes, nothing
  else.
* The request-head check is one C pass over bytes already in cache (the
  read buffer, passed without a copy). Skipping it saves 560 instructions
  / ~35 cycles on hello (9,491 -> 8,931; ~1% of its cycles), about 30 ns
  for loadgen's 69-byte head in a C loop. A two-phase rewrite (16-byte
  NEON/SSE2 classification of the whole head, then `memchr` per line) was
  slower (41 vs 30 ns, 121 vs 97 ns on a 375-byte browser head) and was
  dropped; so was a bound-free name loop (no gain). On the page both are
  inside the noise (470 k instructions per request).
* Responses that set fields of their own paid more: every field went
  through 3-5 `String#index` calls (each converts a byte offset to a
  character index), and the clash check looked all five default names up
  in the response's table. Now one C pass per name and per value
  (`HttpGuard.rusp_resp_name_ok` / `rusp_resp_value_ok`, same rules, NUL
  in a name refused too), and the smaller table is looked up in the
  larger: a response setting two fields (`/echo_header` of the security
  fixture) went 22,038 -> 20,658 instructions (-6.3%), 8,130 -> 7,673
  cycles (-5.6%). Hello and page (no fields of their own) are unchanged:
  9,447 -> 9,490 and 470.5 k -> 469.9 k instructions, CPU time inside the
  spread (hello 1.643 -> 1.622 µs, page 55.0 -> 59.1 µs with ±5 µs between
  rounds on the shared machine).

### Views (XSS)

* `<%= %>` escapes `& < > " '` (C fast path and Ruby fallback agree);
  helpers return `SafeString`; `SafeString#+` escapes its argument.
* **JSON is HTML-safe**: every JSON string Rusp writes (`render json:`,
  `to_json`, `JSON.generate`, cable frames) escapes `<`, `>`, `&` as
  `< > &` and U+2028/U+2029, so
  `<script>var d = <%== @post.to_json %></script>` cannot be closed by a
  `</script>` in the data. `json_escape(s)` does the same for JSON from
  elsewhere.
* `link_to`, the block form and `button_to` turn `javascript:`,
  `vbscript:` and `data:` URLs into `#` (whitespace and control bytes
  inside the scheme are ignored, as browsers do).
* `button_to confirm:` writes the message as a JSON string literal inside
  the handler: HTML escaping alone let `');alert(1);('` out, since the
  browser decodes `&#39;` before running the handler.
* `t("..._html", ...)` escapes every interpolated value, `count:` too
  unless it is a number, and a String `default:` (both were raw).
* Attribute names from a Hash (`tag_attributes`, `link_to` extras, `data:`
  and `aria:` keys) are dropped unless they are valid names, so a key from
  user data cannot add `onmouseover=`.
* The `Sanitizer` (`sanitize`) is an allowlist; URL attributes must be
  relative or http/https/mailto/tel.
* Memory safety: the C escapers decline (and the Ruby path copies first)
  when the source lies inside the destination buffer (`out << h(out)`),
  where growing the buffer could free the source mid-copy.

### Uploads and storage

* Multipart: at most `RUSP_MAX_MULTIPART_PARTS` (128) parts, 16 KB of
  part headers, a validated boundary; file names are reduced to their last
  component without control bytes; a part's Content-Type is kept only if
  it is a plain media type. Parts over `RUSP_UPLOAD_MEMORY_BYTES` go to a
  temp file created with `O_EXCL` and mode 600 (it was 666 minus the
  umask, in a shared /tmp), and a request whose body fails to parse after
  large parts removes those files (they used to stay forever: a way to
  fill the disk).
* Image variants are made by Rusp's own codec in the binary
  (`lib/rusp/storage/image.rb`: PNG, JPEG, GIF, lossless WebP in; PNG,
  JPEG, GIF, WebP out), not by an external tool, so SVG/MVG/PostScript/PDF
  never reach a decoder; at most 16384 pixels per side and 50 megapixels.
  See "Image codec" below for its review.
* Storage: blob paths are SHA-256 based (a direct upload's, random),
  named paths drop `..`; signed
  blob URLs (HMAC from `derive_key`, expiry and disposition bound,
  constant-time check); HTML, SVG and anything not inline-safe is served
  as an attachment with `nosniff`.

### Job monitor

`/rusp/jobs` (failed jobs' arguments and errors, retry, discard) needs
HTTP Basic with `RUSP_JOBS_PASSWORD` outside development, else 403; with
the operations dashboard configured it follows the dashboard's rules.
`RUSP_JOBS_DASHBOARD=1` used to open it to anyone.

### Memory safety of the C fragments

Every `ffi_source` block was read for buffer sizes, length arithmetic,
NUL termination and lifetimes (server/native.rb, net/socket.rb,
cable/cable.rb hub rings, crypto, view/escape.rb, telemetry/native.rb,
record/adapters/sqlite.rb). Fixed:

* `tm_sql_norm` (telemetry SQL fingerprints) could write its NUL one byte
  past a 1024-byte stack buffer when a statement's fingerprint ended in
  `(?)` at the boundary; the loop now keeps room for its largest step.
  Confirmed with AddressSanitizer before and after.
* the escapers' aliasing case (see Views).
* `MyNative` (MySQL rows and column definitions, read in C straight from
  the socket buffer): an 8-byte length-encoded integer of up to 2^63 - 1
  passed the bounds check `p + l > len` by overflowing it, so a hostile
  server, or anything between Rusp and an unencrypted MySQL connection,
  made `memchr` (a DECIMAL cell) or the column-name copy read across the
  address space: a worker crash (SIGBUS/SIGSEGV) per query, with
  potential reads of adjacent heap. Lengths above 2^62 are now refused
  (such a value is never a length; an OK packet's counts that large go to
  the Ruby reader). Found by `test/fuzz/native.rb` in its first second.
* `PGNative`'s CommandComplete row count multiplied past 64 bits on a
  long digit string (signed overflow; UBSan): capped at 18 digits.

Rules the fragments follow: every pointer+length pair comes from a Ruby
String's own `bytesize` (callers pass plain locals, never expressions --
Spinel then passes a copy); reads stay below the offsets the caller
checked (`rusp_head_end` returns the CRLFCRLF offset, so `e + 3` is in
bounds); `:binstr` results live in static buffers sized for the largest
request; shared-memory ring indexes are masked with the ring size.

### SQL and the database protocols

* Values are always bound: hash conditions, ranges, `IN` lists,
  subqueries, `?` placeholders (PostgreSQL extended protocol, MySQL
  COM_STMT_EXECUTE, SQLite `sqlite3_bind_*`); `quote_name` doubles `"`;
  `limit`/`offset` are integers; LIKE patterns from `search`/admin are
  escaped.
* **`order` / `pluck` with a String** accept column names only (with
  ASC/DESC and NULLS FIRST/LAST, optionally table-qualified):
  anything else raises `Rusp::UnknownAttributeReference`.
  `Arel.sql("LOWER(title)")` / `Rusp.sql(...)` vouch for trusted SQL.
  Before, `order(params[:sort])` was an injection point.
* **No stacked statements** from queries a Relation builds: PostgreSQL
  used the simple protocol (which runs `a; b`) for any bind-less SQL with a
  `;`, and MySQL connected with CLIENT_MULTI_STATEMENTS for every query.
  Now several statements run only from a migration's `execute` or
  `connection.execute` (raw SQL the app wrote); MySQL switches
  multi-statements on (COM_SET_OPTION) just for those.
* **Quoting assumptions are enforced**: PostgreSQL connects with
  `standard_conforming_strings=on`; a configured MySQL `sql_mode` keeps
  `NO_BACKSLASH_ESCAPES` and `ANSI_QUOTES` (a `sql_mode` without them made
  `'...\'` break out of a quoted literal).
* **Authentication downgrades**: PostgreSQL refuses to send a cleartext
  password over TCP unless `allow_cleartext_password: true` (a man in the
  middle can ask for it); MySQL's caching_sha2_password full
  authentication over TCP trusts the RSA key the server sends only with
  `get_server_public_key: true` (as libmysqlclient), else use a Unix
  socket; a MySQL `ssl_mode` asking for TLS (any case) is refused, never
  silently downgraded. Rusp's database clients do not speak TLS: across
  untrusted networks use a Unix socket or a tunnel.
* **SQLite NUL bytes**: a String holding NUL is stored as a BLOB (TEXT is
  read back up to the first NUL, so `"admin\0x"` read back as `"admin"`,
  past a uniqueness check).

### Cookies and sessions

* The session is an AES-256-GCM encrypted cookie (`_rusp_session`;
  HttpOnly, SameSite=Lax; Secure with `RUSP_SESSION_SECURE=1` or
  `RUSP_FORCE_SSL=1`); `encrypted` cookies likewise, the cookie name bound
  as associated data and an expiry enforced inside the payload; keys come
  from HKDF-SHA256 of the secret; `SECRET_KEY_BASE_FALLBACKS` rotates.
* **Signed cookies** now MAC `name=value` with a key derived for that
  purpose (cookie metadata: the cookie's name is the purpose). The MAC used to cover the value alone,
  keyed by the raw secret, so a value signed for one cookie (perhaps one
  holding user input) was valid under any other name. The legacy
  pre-encryption session format, whose MAC bound no name, is no longer
  read.
* Cookie jars ignore cookies that are not UTF-8 and stop at 256 cookies.
* `reset_session` clears the session (and so the CSRF token); call it on
  login and logout (fixation).

### Invalid UTF-8 from clients

Found by the parser fuzzer (`test/fuzz/parsers.rb`): raw non-UTF-8 bytes
in a query string, a form body, a multipart part's headers or a
`filename*`, or a cookie made String methods raise `ArgumentError` deep in
request handling -- a 500 (and an error log line) for any client that
sent one. Query and form parameters that do not decode to UTF-8 are now a
400, multipart headers and fields likewise, an undecodable
`filename*` falls back to `filename`, and such cookies are ignored.

Also found by the long fuzzer run: an `Accept` header with an absurd
`q=` value (`q=3e300`, `q=33333333333333333333`) made `request.format`
raise (Float to Integer overflow), and a non-ASCII signed cookie value
made the HMAC raise `Encoding::CompatibilityError` -- both a 500 for any
client; both fixed.

The protocol fuzzer found that a hostile or broken database server could
make the clients raise `FrozenError` (a field read past the end of a short
message is `nil.to_s`, the frozen empty String) and that PostgreSQL
DataRow field lengths were not checked against their message (reads ran
into the next message). Fields must now lie inside their message, message
lengths are capped at 1 GB, SCRAM iteration counts at 10^6.

### Image codec

`lib/rusp/storage/image.rb` (about 2,500 lines of C) decodes uploads when
variants are made. Reviewed independently after it landed, and fuzzed on
its own under ASan+UBSan (`test/fuzz/image.rb`):

* Checked and correct: `w*h*channels` and row strides in `size_t` after
  `fi_dims_ok` (16384 per side, 50 megapixels); `fi_alloc` checks the
  multiplication; inflate (code-length trees refuse oversubscription,
  distances checked against the output, output bounded by the expected
  size); JPEG Huffman tables (counts checked, value index bounded),
  coefficient buffers sized from whole MCUs, spectral ranges and al checked;
  GIF frames widen the canvas instead of writing past it, LZW codes and the
  stack bounded; WebP prefix codes (symbol counts, complete codes), colour
  cache indexes, backward distances, transform sizes, at most 4096 groups.
* Fixed -- decompression bombs. A 389 KB PNG (16384 x 3051 RGBA at 16
  bits) peaked at 577 MB, 1.3 GB with a large target box (the resize keeps
  16 bytes per pixel). Each call now has a memory budget
  (`Image.max_memory`, `RUSP_IMAGE_MAX_MB`, default 512 MB) charged by the
  large buffers, and a PNG's image is allocated before its inflate so a
  bomb fails before any work: 0.00 s, 2 MB.
* Fixed -- CPU. A 4.3 KB progressive JPEG of 16384 x 3048 with 300 empty
  scans took 7-15 s: every scan decoded every block from padding. A scan
  now stops where its data ends (a truncated file still decodes what it
  has): 0.04 s.
* Fixed -- `rusp_image_size` / `rusp_image_pixel` freed an
  uninitialized pointer for an empty input (the Ruby wrappers never pass
  one; the harness did).

The per-thread result buffers of the codec and of the C crypto (Base64,
digests, HMAC, AES-GCM) are returned with length 0 on every failure, so a
caller never receives another request's bytes; MAC and tag checks stay
constant-time (`Rusp.secure_compare`, and the OR-accumulated tag compare
in C); GHASH is branch- and table-free (PMULL, else BearSSL's
multiplications with holes). The portable HMAC now zeroes its key-derived
pads before freeing them.

## Fuzzing

* `test/fuzz/fuzz.rb` (black box, over sockets): random and mutated HTTP
  requests and WebSocket sessions against a running app, in random
  fragments; the server must never crash, hang or answer malformed HTTP.
* `test/fuzz/parsers.rb` (in process, compiled by Spinel): mutation
  fuzzing of the request parser (with the C head scanners and HttpGuard),
  JSON, multipart, query strings, cookie jars and the signed/encrypted
  cookie readers, the cable message scanner and unmasking; and of the
  PostgreSQL and MySQL protocol readers against fake servers that answer
  with mutated transcripts. Only the errors a caller handles may escape.
  `--asan` compiles the driver's C with `-fsanitize=address,undefined`
  (without stack redzones: Spinel raises by `longjmp` from its
  uninstrumented runtime, which leaves stale stack poison and false
  reports).
* `test/fuzz/image.rb`: the image codec's C alone, with full ASan+UBSan,
  a mutation loop over every format and the crafted bombs.
* `test/fuzz/native.rb`: the other C fragments that read untrusted bytes,
  each extracted from its Ruby file and compiled alone with full
  ASan+UBSan (stack checks included), every input in a buffer of exactly
  its size (in the server the bytes sit in a larger buffer, where an
  over-read goes unseen). Each target also checks its answers:
  `head` (`HttpGuard.rusp_head_parse` against `rusp_head_valid`, and
  against itself on every prefix), `cable` (`rusp_cable_scan`'s offsets
  and interned keys in bounds; unmasking twice restores the bytes),
  `pg` and `mysql` (the row parsers driven as the adapters drive them,
  into the `rusp_rr_*` result store, every cell and name read back),
  `escape` (the in-place HTML/JSON/integer writers and the streamed-row
  writer against reference escapers, over a stand-in String runtime whose
  every growth moves the buffer), `rsa` (the RSA private operation on
  mutated keys, messages and blinding pairs: a signature made with a
  reused pair equals the fresh one, a corrupted pair is refused, never a
  wrong signature), `filter` (the log filter: bounds, every byte readable
  as a C string, idempotent; first four threads at once against
  single-threaded answers). `test/run_all.sh` runs 300,000 inputs per target
  (`FUZZ_NATIVE_ITERS`), 1,500 for `rsa` (`FUZZ_NATIVE_RSA_ITERS`).

### Security headers and Content-Security-Policy

Every response carries (one precomputed string, no per-request work):
`X-Content-Type-Options: nosniff`, `X-Frame-Options: SAMEORIGIN`,
`Referrer-Policy: strict-origin-when-cross-origin`, and a baseline
`Content-Security-Policy: base-uri 'self';
object-src 'none'` (it cannot break a page's own scripts or styles; it
stops `<base>` injection and plugin content) and `Permissions-Policy:
camera=(), microphone=(), geolocation=()`.
`RUSP_FORCE_SSL=1` (TLS terminated in front) adds
`Strict-Transport-Security: max-age=63072000; includeSubDomains` and makes
the session cookie Secure.

A per-app policy, as a string or through the CSP DSL (`lib/rusp/security/csp.rb`):

```ruby
Rusp.content_security_policy do |p|
  p.default_src :self, :https
  p.img_src     :self, :data
  p.object_src  :none
  p.script_src  :self, :nonce     # <script nonce="<%= content_security_policy_nonce %>">
end
Rusp.content_security_policy(report_only: true) { |p| ... }
Rusp.permissions_policy { |p| p.camera :none; p.geolocation :self }
Rusp.security_headers "X-Frame-Options" => "DENY"   # nil removes one
```

A policy naming `:nonce` is sent without the nonce source until a view
calls `content_security_policy_nonce`; that response carries the policy
with its own random nonce. Sources with `;`, `,` or line breaks are
refused at boot. A header an action sets itself replaces the default.

### TLS client and X.509

Checked and correct: every chain link's signature, CA:TRUE and keyCertSign
and pathLen on issuers, validity of every certificate, unknown critical
extensions refused, SHA-1 refused, the leaf's serverAuth EKU and
digitalSignature usage, SAN-only hostname matching (one leftmost wildcard
label, IPs only against IP SANs), CertificateVerify over the transcript,
constant-time Finished, records capped at 2^14+256, no switch to turn
verification off. TLS 1.2 is offered for servers without 1.3, restricted
to ECDHE (X25519/P-256) with AES-GCM; the ServerKeyExchange signature is
checked against the certificate key (whose type must match the suite),
the RFC 8446 downgrade marker is refused, renegotiation never happens,
the extended master secret is used when offered (required with
`RUSP_TLS12_REQUIRE_EMS=1`). A HelloRetryRequest may only ask for P-256
(once). P-256 ECDH is constant-time C (`lib/rusp/net/p256.rb`): masked
Montgomery arithmetic, complete formulas, a masked table scan; peer points
validated on the curve.
RSA PKCS#1 v1.5 compares the whole encoding (no Bleichenbacher e=3
forgery); ECDSA checks 0 < r, s < n and points on the curve; X25519
refuses an all-zero shared secret.

Fixed: the path search tried every ordering of the server's certificates;
nine that sign each other meant about a million signature checks (a CPU
attack from any server the app contacts). A chain now gets 100 signature
checks; RSA public exponents must be odd and at most 2^33.

### Passwords and login

bcrypt at cost 12 (`RUSP_BCRYPT_COST`), 16-byte salts from the OS CSPRNG,
constant-time comparison; `has_secure_password` refuses passwords over 72
bytes (bcrypt ignores the rest). `Rusp::BCrypt.dummy_verify`
spends a bcrypt and answers false: the generated sessions controllers (and
the examples) call it when no account matches, so a login for an unknown
email takes as long as a wrong password and timing does not reveal which
emails have accounts (`authenticate_by` does the same). A digest-less account
costs a bcrypt too. Generated login actions are rate limited.
`SecureRandom` reads `arc4random_buf` (macOS/BSD) or `getrandom(2)`.

### Admin, telemetry dashboard and error pages

* The admin UI answers 403 unless `authorize` or `http_basic` is
  configured; `protect_from_forgery` always; only declared form fields are
  assignable (digests, tokens excluded by default); sort and filter
  columns come from the resource definition; values bound; LIKE escaped;
  CSV output guards against formula injection; every value escaped.
* The telemetry dashboard is off outside development unless configured
  (basic credentials, compared in constant time); its actions need CSRF
  tokens; `Cache-Control: no-store`; SQL shown as fingerprints; no
  environment, headers or cookies are recorded; secrets (password, token,
  secret, api_key, ... as words or suffixes) are filtered from errors,
  logs, job arguments and backtraces. Since this audit the same filter
  runs on every log line, telemetry or not.
* Errors: `text/plain` with nosniff; exception class, message and
  backtrace only with `RUSP_ENV=development`; JSON errors for API
  clients.

### Credentials

`config/credentials.yml.enc` (and `config/credentials/<env>.yml.enc`) is
AES-128-GCM with a random 12-byte IV and a 16-byte tag, Rails' credentials
format, under `RUSP_MASTER_KEY` / `RAILS_MASTER_KEY` or `config/master.key`
(`config/credentials/<env>.key`): 32 hex characters, written mode 600 by
`rusp credentials:edit`, which never prints a key and adds the key files
to `.gitignore`; `rusp new` leaves `config/master.key` and
`config/credentials/*.key` out of the Docker image. A wrong key or a
modified file is refused (the tag). `credentials[:secret_key_base]` backs
`Rusp.secret`. Files of earlier Rusp versions (AES-256-GCM, 64-character
key) still open, and the next `rusp credentials:edit` rewrites them under
a new 128-bit key. Keep the master key out of the repository and the image.

### Denial of service, summary

Linear-time parsing everywhere on request data (resumable chunked
decoding, in-place buffer growth, no rescans); bounded Hash sizes against
hash flooding (Spinel's String hash is unseeded); bounded numbers; JSON
depth 100; head/body/field/part/param/subscription limits; slow-client
deadlines (head, idle, keep-alive, write); slow WebSocket consumers cut
off at 8 MB queued; at most `RUSP_MAX_CONNECTIONS` per event loop (also
bounded by the process's file descriptors); regular expressions applied to
request data are simple (no nested quantifiers).

### Features from the features branch (master 962f1aa)

Reviewed against the defaults above; what each one does about them:

| Feature | Result |
|---|---|
| OAuth (`Rusp::OAuth`, `rusp generate oauth`) | state (24 random bytes, constant-time check, bound to the provider) and PKCE S256 kept in the encrypted session and deleted on the callback; the callback is a GET, so CSRF tokens do not apply and the state is what stops login CSRF; `return_to` is a path the server stored, and `redirect_to` refuses other hosts. Accounts are linked by address only when the provider marks it verified (GitHub's `/user/emails`, OIDC `email_verified`; providers without the flag never link). **Fixed:** an unconfirmed account found by a verified address is reset first (new random password, sessions and two-factor setup dropped), so a squatter who signed up with someone's address before them cannot keep a way in (account pre-hijacking). |
| Generated authentication (gem rusp_auth, `gems/rusp_auth/cli.rb`) | Registrations use `permit`; password reset tokens are HMACs bound to the digest, 15 minutes, single use; confirmation tokens bound to the address, 3 days; session rows are random tokens in a signed cookie (a database leak alone forges nothing), new on each sign-in, server-side 30-day limit, all dropped on reset; the CSRF token is renewed at sign-in; unknown emails run `dummy_verify`. TOTP: RFC 6238, ±1 step, the last used step is stored so a code cannot be replayed, secret stored with `encrypts`; recovery codes are SHA-256 digests (50 random bits each), single use. **Fixed:** two-factor attempts were limited per IP only, so a botnet holding the password could share out the code space; now also 10 per account per 15 minutes from any address (`Rusp.throttled?`), after which the pending sign-in is dropped. |
| `Rusp::Webhook.verify` | HMAC-SHA256 over `t.body`, constant-time, timestamps older or newer than 300 s refused; within that window a captured request can be replayed, so receivers should drop repeated `Rusp-Webhook-Id`s. **Fixed:** deliveries went to any address; they now refuse loopback, private, link-local and CGNAT peers (the SSRF guard, per connection, so redirects and DNS are covered) unless `RUSP_WEBHOOK_ALLOW_PRIVATE=1`. |
| S3 (SigV4, presigned URLs) | Expiry clamped to 1 s..7 days; storage redirects sign for the remaining life of Rusp's own token (at least 60 s); the secret key is used only inside the HMAC chain and never formatted into errors or logs; requests do not follow redirects. **Hardened:** `signature` joins the log filter words, so `X-Amz-Signature=` and `signature=` values never reach a log line. |
| Maintenance mode | The bypass cookie is HMAC(secret_key_base, "maintenance\|" + secret), compared in constant time; a forged cookie is a 503. **Fixed:** the cookie lacked `Secure` under HTTPS or `RUSP_FORCE_SSL`; the secret path is compared in constant time. The path itself is by design a yes/no answer for one guess, so pick a long random `--secret` (it may also appear in the request log line of the visit). |
| `features:enable`, `down`/`up` | CLI only (`bin/<app>` arguments and a file next to the server); no route reaches them. |
| Middleware (`Rusp.use`) and `redirect("/new/%{id}")` | Hooks run before the router and CSRF, for every request; their exceptions are 500s without details outside development, and their headers go through the same CR/LF/NUL filter as all headers. `%{}` values are percent-encoded (`/`, `#`, `?`, CR, LF included), so they cannot change the host or split headers. **Fixed (all redirects):** `redirect_to`'s same-host check accepted `/\t/evil.com`, which browsers read as `//evil.com` (they delete TAB/CR/LF inside URLs); control characters now make a URL foreign. |
| `/openapi.json` | Served only when the app calls `Rusp.openapi`, in every environment (it describes what the API already exposes); columns named like digests, passwords, secrets, tokens and `otp_*` are left out. Leave it out of production configs if the API is private. |
| Streamed reads (master bc12859: `Relation#to_json_with`, streamed template loops) | A streamed loop is generated only for `<%= %>` output lines (`Rusp.out_into`); `<%==`, `raw` blocks or any other line keep the loop as written. Cells go through the same writers as the ERB path: `rusp_html_append` for TEXT (the escaper `Rusp.out_into` uses), decimal for integers, nothing for NULL, and FLOAT/BLOB (a String with a NUL is stored as a BLOB) through `Rusp.out_into` itself; slices are taken only on ASCII cells, then escaped. `to_json_with` writes TEXT through `rusp_json_str_append`, the same `< > &` U+2028/2029 escaping as `JSON.generate`. Tests: hostile names, descriptions and slices in `/catalog` (views test), and a `</script>` title through streamed JSON (parity test). |
| `Rusp::SystemTest`, factories | Required only by `rusp test`'s generated `tmp/rusp/test_main.rb`; `rusp build` never loads `lib/rusp/testing` or `test/factories`, and production binaries contain neither. |

Lower-risk notes: sign-in is limited per IP (10 per 3 minutes), not per
account or per email-and-IP pair; the OAuth start is a
GET link (not a POST, the CVE-2015-9284 mitigation some OAuth clients apply),
which at worst starts a flow for the victim's own provider account;
`Rusp.throttled?` shares counts between workers only when the table exists
before they fork, which any `rate_limit` declaration ensures.

**Single use under concurrency (fixed).** The generated code read a
user, checked a TOTP step, recovery code or reset token against it, and
wrote the change afterwards: two requests carrying the same code at the
same moment both passed the check. Each consume step is now one
conditional UPDATE whose changed-row count decides
(`UPDATE users SET otp_last_step = ? WHERE id = ? AND otp_last_step < ?`;
recovery codes swap the stored digest list only if it is still the one
read; a reset sets the new digest only if the digest the token was bound
to is still there; confirmation sets `email_confirmed_at` only while it is
NULL). `test/auth_feature_test.rb` fires six simultaneous challenges with
one code (one recovery code) and four simultaneous resets with one link,
and expects exactly one success each.

**Rate-limit table (fixed).** It was direct-mapped: a key landing on
another's slot reset that key's window, so the limiter failed open on
collisions. It is now 4-way set-associative (`lib/rusp/security/rate_limit.rb`):
a key stays in its set while it has hits; a new key takes an empty slot,
then an expired one, then the one with the fewest hits this window; the
set index is mixed with a random seed chosen at boot (Spinel's String hash
is unseeded); a set that keeps changing under a hit (8 tries) counts the
hit as over the limit. No allocation; per hit, measured in a C loop (20 M
hits, M-series, -O2): 2.5 ns with 64 live keys (direct-mapped 1.6), 3.7 ns
with 4,096 (2.1), 12 ns when 200,000 keys overflow the 65,536 slots and
every hit evicts (2.3): under 1% of the cheapest request in the worst case.

### Features of the full-stack round (2026-12-24)

* **Streaming responses**: a Live action's head goes out with the
  security headers and `Cache-Control: no-cache`; header values pass the
  same CR/LF checks as other responses; a client that stops reading holds
  the producer at 64 KB (backpressure), and the write timeout still cuts
  it off; a disconnect raises in the action so `ensure` blocks release
  what they hold. Server-sent event names and ids lose CR/LF (no field
  injection).
* **Signed URLs**: HMAC-SHA256 under a key derived from SECRET_KEY_BASE
  for that purpose only, compared in constant time; the expiry is inside
  the signed text.
* **Direct uploads**: creating a blob is a CSRF-protected POST with a
  size limit; the disk PUT needs a signed, 10-minute token and is checked
  against the declared size and SHA-256 before anything is written; the
  S3 PUT is presigned over the content type, the length and
  `x-amz-checksum-sha256`, so the bucket refuses other bytes, another
  type or another size. Blob references in forms are signed ids (a forged
  one is a 404). Downloads keep the inline rules (HTML/SVG as attachments).
  *Fixed in the audit after the round:* a direct-upload blob's key was the
  SHA-256 the client declared (content addressing), and nothing required
  its bytes: anyone who knew a stored file's digest -- the S3 key of
  every presigned download -- could create a blob for it, attach it and
  read the file for good, and keep the bytes alive past the owner's purge.
  Direct uploads now get a random key (the digest goes in `checksum`, and
  the PUT is checked against it). *Also fixed:* the S3 PUT did not sign
  the length, so a client could declare 1 byte (within `max_size`) and
  store 5 GB whose checksum it sent.
* **Inbound mail**: the relay refuses everything unless
  `RUSP_MAILBOX_PASSWORD` is set and matches (digest compare); the MIME
  parser works on bytes and never evaluates content; mailbox code gets
  decoded text. *Fixed in the audit after the round:* anyone who can email
  the domain feeds the parser, and one message pinned or crashed the
  worker that parsed it (in the HTTP request, then in each job retry,
  with the relay retrying for days): multiparts nested without a limit (a
  native stack overflow: Spinel has no stack guard), repeated header
  fields and RFC 2047 encoded words were joined by copying everything
  before them (400,000 `X-A: a` lines: hours of CPU). Nesting stops at 16
  levels (deeper is one opaque part), a message keeps 512 parts, a header
  block 1,000 fields, a value 1,000 encoded words, and joins are linear.
  Attachment filenames (RFC 2231 can spell `../` and NUL) are sanitized as
  uploads' are.
* **Rich text**: stored HTML passes the sanitizer's allowlist on every
  assignment and again when rendered with `rich_text`.
* **Magic links**: 15 minutes, bound to a nonce that one conditional
  UPDATE moves (single use under concurrency), opened by a POST (scanners
  that fetch links do not consume them); unknown addresses get the same
  answer.
* **Several databases**: a write in the reading role raises before it is
  sent; routing depends on table names in the SQL Rusp builds, never on
  request input. *Fixed in the audit:* the read/write test took
  `WITH ... DELETE`, `PRAGMA x = 1`, `EXPLAIN ANALYZE DELETE ...` (which
  PostgreSQL runs) and `SELECT 1; DELETE ...` for reads: those now count
  as writes. And a streaming action's fiber shared the
  process's `connected_to` state with every request the loop served while
  it was parked: tenant A's stream left `shard: A` set for tenant B's
  request, and resumed on B's shard (cross-tenant reads and writes), or a
  `role: :reading` stream made every write on the worker raise. Each fiber
  now carries its own role, database, shard and prevent_writes across its
  parks (`LiveStream#resume_fiber`). A transaction held open across a park
  is still shared (SQLite: one connection per process): do not stream
  from inside one.
* **PageCache** (whole responses per worker, keyed by the app, invalidated
  by SQLite's data version): only a 200's body and type are kept, never
  headers or cookies (a hit runs the request's own before_actions, and
  sets their cookies, again). A page whose rendering set a cookie, or that
  shows a flash, is sent but never kept. The session's CSRF token is never
  kept: the stored page has a hole wherever the token appeared, and each
  hit fills it with that request's own token (a key that forgot the viewer
  used to hand one viewer's token, and with it forged requests, to the
  next visitor). In the gzip form the token goes in as a stored deflate
  block between parts compressed apart (full flushes), with the CRC-32
  combined: no compressed byte depends on it, so the token is outside
  what BREACH measures, and a hit compresses nothing. PostgreSQL and MySQL
  have no data version (`DB.version` is 0), so `cache_page` always misses
  there and in multi-database apps.
* **Signed GlobalIDs**: the hash form (`{"gid","purpose","expires_at"}`)
  inside a purpose-bound message ignored its `expires_at`; honoured now.
  (Defence in depth: the compatible tokens never carry that form inside
  a purpose envelope, and the bare form is refused whenever a purpose is
  asked for, so no issued token was affected.)
* **Range**: a number past 64 bits raised (Integer overflow: a 500 and an
  error log line per request); it now clamps (past any size).
* **Examples**: Campfire served uploads inline with the uploader's
  Content-Type: an attachment `x.html` of type `text/html` ran script on
  the Campfire origin for whoever opened it, and an "avatar" did the same
  from a public, unauthenticated URL. Files outside the inline-safe types
  (`Rusp.inline_safe_type?`: raster images, video, audio, PDF, plain
  text) now download as attachments, and avatars are served only as
  raster images. `send_file` itself serves the type the app gives.
* **Console**: a development tool on the interpreter; the release binary
  has no eval and no console.

### Integrations (audit of 2026-12-25)

* **Mail ingress.** Mailgun: HMAC-SHA256 over timestamp and token,
  compared in constant time, a 2-minute window, each token claimed once
  in a table shared by every worker (a replay inside the window stores
  nothing). Mailgun signs the token and timestamp only, not the message:
  a signature captured in transit authorizes one message, whichever
  arrives first. Postmark and SendGrid: HTTP Basic against
  `RUSP_MAILBOX_PASSWORD` (constant time; refused when unset); SendGrid's
  optional ECDSA P-256 signature covers timestamp and body. *Fixed:*
  Postmark's JSON is parsed with the untrusted-input limits; a Mailgun
  token longer than the replay table's column made the claim fail and the
  message dropped silently (tokens over 200 bytes are refused). The MIME
  parser behind all three is the bounded one (Inbound mail above).
* **Webhook verifiers** (`Rusp::Webhook`): constant-time comparisons,
  raw-body MACs, Stripe's multi-signature header with one timestamp.
  *Fixed:* `verify_hmac(timestamp_header:)` with a template that does not
  sign `{timestamp}` checked a timestamp the signature does not cover (a
  captured request replays with a fresh one); that call is now an
  ArgumentError.
* **Error reports (Sentry)**: the event carries the exception, the
  backtrace, the method and path; no cookies, headers, bodies or
  parameters; secret-looking query values and key=value pairs in
  messages are filtered. *Fixed:* paths carry credentials
  (`/passwords/<token>/edit`, signed ids, storage URLs) and were sent
  whole, and a middleware error's context (`middleware: GET /x?token=...`)
  carried its raw query: token-like path segments become `[FILTERED]` and
  every request context's query is filtered.
* **Redis**: replies are bounded (bulk size, element count, line length,
  nesting). *Fixed:* RESP3 attributes recursed at the same depth, so a run
  of them (4 bytes each) from a hostile server or a man in the middle on a
  plain `redis://` connection recursed without a limit (CRuby:
  SystemStackError; native code: a stack overflow unless the compiler
  makes it a tail call). Attributes now count against the nesting limit.
  AUTH over `redis://` sends the password in the clear: use `rediss://`.
* **RSA** (`lib/rusp/crypto/rsa.rb`, Google service accounts): Montgomery
  arithmetic with masked selects, fixed windows with masked table reads,
  CRT, base blinding (refreshed every 32 signatures, squared between),
  the signature checked with the public exponent before it is returned,
  secrets wiped. Reviewed and fuzzed (native target `rsa`, and the
  `gcp_key` parser target): no finding.
* **TLS client (1.3 and 1.2)**: TLS 1.2 only with ECDHE and AES-GCM, the
  downgrade sentinel checked, no resumption, no renegotiation (a
  HelloRequest gets a warning), the ServerKeyExchange signature verified
  with the certificate's key of the matching type, the extended master
  secret used when offered (`RUSP_TLS12_REQUIRE_EMS=1` requires it).
  *Fixed:* after the handshake a server could announce a huge handshake
  message and have it buffered (now bounded as during the handshake in
  1.3, and refused at once in 1.2).
* **Direct uploads to Cloud Storage** now sign
  `x-goog-content-length-range: n,n` (the declared size): a larger body
  is refused. Azure's SAS cannot bind a length: on Azure, `byte_size` is
  the client's word (the blob row records it; the stored object may be
  larger, up to Azure's limit per PUT).
* **The gem launcher** (`exe/rusp`) runs the command it compiled into the
  per-user cache. *Fixed:* the cache was made with the umask's mode and
  used whoever owned it: with `RUSP_CACHE_DIR` or `XDG_CACHE_HOME` under
  a shared directory, another user could plant the binary it runs. Cache
  directories are now 0700, a directory or binary owned by another user
  or reached through a symbolic link is refused, and group- or
  world-writable ones of the user's own are tightened. It runs only
  `SPINEL` (or `spinel` on PATH) and the C compiler.

### Audit of 2026-12-26 (0.1.0.alpha1)

A review of the release against its own defaults, tested with raw
requests against `test/security/app.rb` and `examples/blog` built
locally, and with the C fragments compiled alone under ASan+UBSan.

| Severity | Finding | Fix | Test |
|---|---|---|---|
| High | **Broadcast hub records ran into each other.** The rings between workers carry records with no sync marker, and a record could be left half written: `Hub.publish_blocking` (job runner, master, app children) gave up after 2 s mid-record, and a worker that died mid-flush was replaced by one starting fresh. The receiver read the next record as the rest of the first -- one stream's payload delivered to another stream's subscribers -- then stalled for good. | A producer that starts afresh (a joining worker, a new job runner or child pid, an abandoned record) bumps the ring's epoch with `sync` at its head; the consumer reads nothing past an unseen epoch, skips to `sync` and drops its partial record. Broadcasts from app children (producer slots past `workers + 2`) were never read; now they are. | `test/unit/websocket_hub_test.rb` |
| Medium | **Smuggling through lenient chunk framing.** A chunk extension could hold a bare LF (`5;\nX`), a size could have leading spaces, and trailer fields were not checked: `0\r\nX: y\n\nGET /admin ...` was one request to Rusp and two to a LF-tolerant proxy. | Chunk lines are hex digits, BWS, then `;` extensions without control bytes; trailers go through the head's C check; a second Transfer-Encoding or one in HTTP/1.0 is a 400. | `test/unit/http_parser_test.rb`, `test/security_feature_test.rb` |
| Medium | **Heap use-after-free under `RUSP_THREADS`.** The log filter's output buffer (used for every log line) and other C results were process-wide statics: one thread's long line reallocated it under another thread's write; lazily built bcrypt, P-256 and gzip tables could be read half built. | `_Thread_local` buffers and trace state; `pthread_once` (or a copy per call) for the tables. | `test/fuzz/native.rb filter` (four threads against single-threaded answers) |
| Medium | **Slow request bodies held connections forever** (only the head had a total deadline): one byte every few seconds kept a socket open past 75 s. | After `RUSP_HEADER_TOTAL_MS`, an unfinished request must have averaged `RUSP_BODY_MIN_RATE` (1024 bytes/s). | `test/security_feature_test.rb` |
| Medium | **Path params skipped the checks query values get**: `/reset/%00null` read as nil (`find_by(token:)` matched NULL tokens), and `/posts/%FF` raised in the action -- a 500 that also feeds the worker error budget. | `Router.segment_value`: invalid UTF-8 is a 400, the null marker stays text. | `test/unit/params_response_test.rb`, `test/security_feature_test.rb` |
| Medium | **`public_only` missed IPv4 inside IPv6**: NAT64 `64:ff9b::a00:1` (10.0.0.1 behind DNS64), `::10.0.0.1`, 6to4. | The embedded address is judged as IPv4; local NAT64, Teredo and documentation prefixes refused; more reserved IPv4 ranges. | `test/unit/security_test.rb` |
| Medium | **Two Host fields were accepted** and `request.host` read the last while proxies route by the first: absolute URLs the app built (a reset link) could name the client's host. | A second Host is a 400 (RFC 9112 3.2), counted in the C head check. | `test/unit/security_test.rb`, `test/security_feature_test.rb`, a `head` fuzz seed |
| Low | **A multipart `filename*` could raise** (`%9` then the first byte of a UTF-8 character: a regexp matched on a split character), a 500 that also feeds the error budget. Found by `test/fuzz/parsers.rb`. | The hex digits are tested byte by byte. | `test/unit/security_test.rb` |
| Low | **Duplicate cookie names: the last one won**, so a session cookie tossed in by a sibling subdomain replaced the user's. | The first wins (the browser's most specific). | `test/security_feature_test.rb` |
| Low | **`Params#to_h` bypassed strong parameters** (`Model.new(params.require(:user).to_h)` took every field). | `to_h` raises unless permitted; `to_unsafe_h` is explicit. | `test/unit/params_response_test.rb` |
| Low | **Log filter gaps**: `user%5Bpassword%5D=`, camelCase keys (`accessToken`, `clientSecret`), `X-Api-Key`; a NUL byte cut a filtered line short. | Key words start at camelCase humps and after percent escapes, `%5D` closes a key, NUL becomes `?`. | `test/security_feature_test.rb`, `test/fuzz/native.rb filter` |
| Low | **`credentials:edit` wrote the master key and the decrypted copy at the umask's mode**, then chmod'ed them. | Created with `O_CREAT` and `O_EXCL`, mode 600. | `test/cli_feature_test.rb` |
| Low (latent) | **The escapers assumed the runtime's growth policy**: `rusp_room` asked for half the room a large append needed and counted on Spinel doubling it. Safe with the pinned Spinel; a heap overflow in every `<%= %>` and JSON string under any runtime that grows less. Found by the `escape` fuzz target at 3,000,000 inputs. | The capacity is checked after the growth. | `test/fuzz/native.rb escape` (a fixed pass of large appends) |
| Low | **Stream names starting with NUL** are the hub's control records (presence); `Rusp.broadcast(params[:room], ...)` could send them. | `Rusp.broadcast` ignores such names. | -- |

Fuzzing in this pass (ASan+UBSan, the C fragments alone, about 1.2 hours
on a heavily shared machine): `test/fuzz/native.rb` at 3,000,000 inputs per
target, then 1,000,000 after the fixes (ten and three times CI), `rsa` at
15,000, the new `filter` target at 1,400,000; `test/fuzz/image.rb` at
150,000 (no memory errors; its slow-input reports came from the machine's
load, an optimized build decodes them in a fraction of a second). The
3,000,000-input `escape` run found the growth assumption above.
`test/fuzz/parsers.rb` (in process, compiled by Spinel) ran 1,000,000
inputs (ten times CI) for http, json, multipart, query, cookies and cable
and found the `filename*` error (the tls, p256, resp, webhook, gcp_key
and database targets were not rerun: the machine was needed for builds); `test/fuzz/fuzz.rb` sent 15,000 HTTP cases
and 1,500 WebSocket sessions (ten times CI) to `examples/chat` with no
crash, worker restart or malformed response. Its HTTP phase reported
hangs only for requests queued behind logins: bcrypt (cost 12) runs on
the event loop, and on the shared machine (load average above 400) one
login took 9-15 s; the cases replayed alone passed unless they were a
login.

Checked and sound in this pass: CL.TE/TE.CL, duplicate and malformed
Content-Length, `Content-Length: +5`/`-1`/huge, hex overflow, obs-fold,
bare CR/LF and NUL in heads, absolute-form and HTTP/0.9 targets,
pipelining (three requests in one write, a GET with a body), header and
field limits; same-host redirects against `//`, `/\`, `/%09/`,
`https:evil`, userinfo and Unicode spaces; `link_to` with encoded and
split `javascript:` schemes; 404 and 500 pages reflect nothing;
CSRF on POST/PUT/DELETE including JSON and `_method` (the override
cannot turn a POST into a GET); session cookie tampering; the WebSocket
frame limits, Origin bypasses (`example.com.evil.com`, case, ports),
channel authorization on every subscription path; `order`/`pluck`
validation and identifier quoting; multipart file names and part limits;
default bind 127.0.0.1; credentials embedded only as ciphertext;
the C of the event loop, sockets, Elastic hand-off, gzip, rate limiter,
crypto (AES-GCM, Base64, digests, bcrypt, P-256), SQLite result store
and escapers (read in full; findings above or under What remains).

## What remains (ranked)

1. Rusp's PostgreSQL and MySQL clients do not speak TLS: across an
   untrusted network use a Unix socket or a tunnel.
2. Spinel's String hash is unseeded; the limits above bound the cost of
   colliding keys but a seeded hash in the runtime would remove the class.
3. Rate limits key on the client address: IPv6 peers behind a proxy need
   `RUSP_TRUST_PROXY`, and one client with many addresses gets a limit
   per address (the per-account two-factor limit does not depend on it).
4. Off macOS, AES uses a portable table-based implementation (cache-timing
   side channels on shared hardware).
5. CSRF tokens are not masked per response. Rusp compresses only what
   PageCache keeps, and the token is never inside that compression (a
   stored block); a cached page that reflects request input next to
   another secret is the app's to avoid (BREACH).
6. Live-view and Turbo stream tokens are HMACs under `secret + "live"`
   rather than `derive_key`, valid for 12 hours, not bound to a session.
7. HTTP and WebSocket event loop (lib/rusp/server/server.rb, owned by the
   HTTP work; described for its owners): a WebSocket's partial frame is
   copied whole into a new buffer and out again on every read, so a client
   trickling a 1 MiB frame in small segments costs time quadratic in the
   frame (about 2 x len per read; seconds of CPU per MiB at 100-byte
   segments), and an idle WebSocket that is not waiting to write never
   times out. Fix: append reads to the connection's inbuf as the HTTP path
   does, and parse once it holds the frame's length. Also, every read sets
   `last_ms`, from which the write timeout is measured, so a client that
   pipelines requests, never reads, and sends a byte every 20 s holds its
   queued output (up to the 1 MB pending cap) indefinitely. Fix: do not
   refresh `last_ms` while `write_wait`, and refresh it when a write makes
   progress instead.
8. Azure direct uploads cannot bind the declared size (see Integrations).
9. The telemetry dashboard shows error contexts with their raw request
    target (query and path), unlike the events sent out; it is behind the
    dashboard's authentication.
10. A large Redis reply that arrives in many reads is parsed again from
    its start on each read (bounded by the reply limits; seconds for a
    reply of a million elements).
11. The worker error budget (`RUSP_WORKER_ERROR_BUDGET`, 50 errors in
    `RUSP_WORKER_ERROR_WINDOW_S`, 10 s) counts every 500. A client that can
    make the app raise -- any action that fails on bad input -- makes a
    worker retire (its WebSockets dropped, its in-memory state lost) every
    ten seconds with 51 requests. Rusp's own decoding errors are 400s, not
    500s (see the audit of 2026-12-26), but an app's bugs still count. A
    budget that only counts errors from several clients, or that a single
    peer cannot exhaust, would close this.
12. HTTP/1.1 requests without a Host field are accepted (RFC 9112 3.2
    asks for a 400; two are refused since the audit of 2026-12-26). An app
    that builds absolute URLs should configure its host rather than trust
    the request's.
13. The WebSocket Origin check compares host and port, not the scheme:
    `http://example.com` is accepted for a site served over https. With
    schemeful SameSite, the browser does not send a Lax session cookie
    from that page, so this matters only to apps that authenticate the
    cable some other way.
14. In development the dashboard and the detailed error pages answer any
    peer. Rusp binds 127.0.0.1 by default; with `HOST=0.0.0.0` in
    development (a container, a shared network) they are open to the
    network. The dashboard's HTTP Basic login is not rate limited.
15. bcrypt runs on the event loop: each login attempt holds its worker
    for the hash (about 250 ms at cost 12), so a burst of logins delays
    every other request on that worker. The generated login is rate
    limited per address; a pool of addresses can still occupy workers.
16. Cross-worker broadcasts reach at most 62 workers (the hub's target
    masks are 62 bits); `RUSP_WORKERS` above 62 is not refused.
17. There is no `sanitize_sql_like`: an app that puts user input in a LIKE
    pattern (`where("name LIKE ?", "%#{q}%")`) must escape `%`, `_` and
    `\` itself (search and the admin do).
18. Process edges (supervision, described for its owners): the master's
    shared-memory lock is taken over only from a holder that no longer
    exists (`kill(pid, 0)`), so a worker SIGKILLed while holding it stays
    a zombie owner until reaped; a job runner wakes its master with
    `kill(getppid())`, which after the master's death signals whatever
    process adopted it; descriptors handed between workers are dropped
    silently when the receiver is at its descriptor limit (`MSG_CTRUNC`).

## Reporting a vulnerability

Report it privately through GitHub's vulnerability reporting on the Rusp
repository (Security, then "Report a vulnerability"), not in a public
issue. Include the Rusp version and Spinel revision (`rusp version`), the
platform, and a reproduction: a request (raw bytes are best), a failing
test, or a fuzzer input (`test/fuzz/native.rb` and `parsers.rb` write the
failing input to `build/fuzz/`). A fix lands with a regression test in
`test/security_feature_test.rb`, `test/unit/security_test.rb` or a
fuzzer seed, and is described on this page and in the CHANGELOG. During
the 0.x alphas, fixes go into the next release.
