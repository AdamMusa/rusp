# Caching

Fragment caching, recyclable keys, touch cascades, collection caching,
`Rusp.cache.fetch` and conditional GET work as the
[Rails Caching guide](https://guides.rubyonrails.org/caching_with_rails.html)
describes: `cache record do`, `cache [message, "v3"] do`, `render partial:,
collection:, cached: true`, `cache_key`/`cache_version`, `belongs_to ...,
touch: true`, `fresh_when`/`stale?` (records, lists, `etag:`) and
`expires_in` (`stale_while_revalidate:`, `stale_if_error:`). `Rusp.cache`
replaces `Rails.cache`. This page covers what differs, and why.

| Layer | API | Invalidated by | Lives in |
|---|---|---|---|
| Whole responses (Rusp's own) | `cache_page(key)` | any commit to the database (`Rusp::DB.version`) | each worker's memory, plain and gzip copies |
| View fragments | `cache`, `cached: true` | the records' `cache_version`, touch cascades | `Rusp.cache` |
| Values | `Rusp.cache.fetch(key, expires_in:, version:, race_condition_ttl:)` | expiry, versions, explicit write/delete | memory (default), `:sqlite`, `:redis` |
| The browser | `fresh_when`, `stale?`, `expires_in` | ETag / Last-Modified | the client |

## Differences in keys and versions

* **Timestamps are microseconds**, as in Rails. Rusp used to store
  `updated_at` to the second, and then two saves in one second gave one
  `cache_version`: a fragment rendered between them was served after the
  second save. Rows stored to the second still read, sort and compare
  correctly (`"10:00:00"` reads as `.000000`). PostgreSQL and MySQL columns
  are `timestamp(6)` / `datetime(6)`.
* **A digest of all of `app/`** is part of every fragment key, computed by
  `rusp build`, instead of a digest of each template and the partials it
  renders. It is simpler, and it also covers helpers and models, which
  shape the output too. The cost: a deploy that changes anything under
  `app/` starts a shared store cold. The memory store starts empty after
  every deploy anyway. The key also holds the template and line of the
  block and the locale.
* `cached: true` reads the whole collection in one `read_multi` (one round
  trip with a shared store) and renders only the misses.

## Never one viewer's data for another

* **Fragments.** One thing in markup every viewer shares belongs to a
  single viewer: the CSRF token of a form. Rusp cuts the session's token
  out of a fragment before keeping it and puts the current viewer's token
  back on every hit. A form inside a cached block works for everyone and
  never hands one session's token to another (`test/views_feature_test.rb`).
* **ETags.** `fresh_when` and `stale?` mix the build digest and, when the
  request has a session, its contents (the signed-in user, the CSRF token,
  a pending flash) into the ETag. Two people sharing one browser never get
  a 304 for each other's copy, and a sign-out or sign-in is a new ETag,
  while the same viewer keeps getting 304s. A request without a session
  gets the shared ETag (`test/http_feature_test.rb`).
* **Pages.** `cache_page` keeps nothing that sets a cookie or shows a flash
  while it renders, and fills each hit's CSRF token holes with that
  request's token (`lib/rusp/controller/page_cache.rb`).

## Stores and forked workers

Every Rusp app runs as forked worker processes, so the choice of store
decides what "the cache" means.

**Memory (the default).** Each worker keeps its own values, bounded in
bytes (`RUSP_CACHE_MB`, default 32 per worker; least recently used
first). It is the fastest store: no serialization, no system call, a hit
is a hash lookup. Fragments and fetched values come out right with
per-worker copies, because the key and version decide the value. Every
worker computes the same thing, and a cold start costs W misses instead
of one.

Explicit invalidation is where a per-process store goes wrong.
`Rusp.cache.delete("settings")` in one worker would leave the other
workers serving the old value (a Rails `MemoryStore` has the same problem
across Puma workers). Rusp fixes this with
a generation table: a 512 KB table mapped before the workers fork, with
one counter per hash slot. An entry records its slot's counter when it is
filled, and an explicit `write`, `delete` or `clear` in any worker bumps
the counter. The other workers then read that key as a miss. A fill (a
`fetch` miss or a fragment render) bumps nothing, because the workers
would otherwise invalidate each other's identical copies forever. A
check costs one memory load; two keys in one slot only cost each other a
miss. `rusp build` maps the table only for apps that cache.

Counters (`increment`) are still per worker in the memory store. A count
shared by every worker needs `:sqlite` or `:redis`.

**`:sqlite`.** One table shared by every worker on the host, in its own
file: `db/production_cache.sqlite3` next to `db/production.sqlite3`, or
`RUSP_CACHE_PATH`. It has to be separate: `cache_page` entries are
checked against the app database's version. A cache table inside that
database moved the version on every cache write, so a `Rusp.cache.write`
or a fragment miss emptied every cached page, and a page whose render
missed a fragment was never kept. The separate file also keeps cache
writes off the app database's write lock. Atomic `increment` (one UPSERT
with RETURNING), `read_multi` in one query (`json_each`), and
`race_condition_ttl` (below). Expired rows are swept by the job runner
five minutes after they expire.

**`:redis`.** For several hosts. Versions, `race_condition_ttl` (an NX
lock; entries stay that long past their expiry), `read_multi` as one
MGET. It fails soft on reads and writes.

Should the default be shared? No. The memory store with the generation
table is correct for fragments, fetches and explicit invalidation. It is
also several times cheaper per hit than a SQLite read plus a JSON decode.
Choose `:sqlite` for values that must be shared (counters, a value too
costly to compute once per worker) or for caches larger than per-worker
memory.

## `race_condition_ttl`

`race_condition_ttl` matters more in Rusp than in a threaded server.
A worker is one event loop. A slow recomputation blocks that worker, and
when a hot entry expires, every worker that sees the expiry at once
recomputes it. All W event loops then stall together. With
`race_condition_ttl:` the first process to see the expired entry pushes
its expiry ahead (SQLite: one `UPDATE ... WHERE expires_at = <old>` that
only one process can win; Redis: `SET NX`) and recomputes. The others go
on answering the old value for that long. Within one worker requests run
one at a time, so the memory store has no race to cover and ignores the
option.

## `cache_page`

Rusp's own, and its largest win on read-heavy pages (Rails moved page
caching out of the framework). A hit runs the before_actions
(authentication and authorization stay per request), skips the queries
and the render, and sends a gzip copy made once. It is invalidated by
`PRAGMA data_version` plus the connection's own change count, which
notices a commit by any worker and by any other program without the app
declaring anything. SQLite only. `RUSP_PAGE_CACHE_MB` bounds it per worker
([settings.md](settings.md)).

## Rejected

* **Per-table page invalidation.** SQLite has only a whole-database
  version. Per-table versions would need two things. First, every write
  path would have to bump a shared per-table counter. Writes from other
  programs (a console, a migration, `sqlite3`) never would, so the
  whole-database version would still be needed and would still invalidate
  everything. Second, every page would have to know which tables its
  queries read, which raw SQL and joins make unreliable: a miss means a
  stale page, a correctness bug. The gain is also small where it would
  count. In a chat-like app the only frequent write (a new message)
  touches the message, membership and search tables, which the hot pages
  (room, sidebar, message pages) all read, so per-table invalidation would
  expire the same pages. Not built.
* **Expressing `cache_page` through `fresh_when`.** They work at different
  layers: one saves the server's work, the other the transfer to one
  client. An app can use both. A page-cache hit could answer 304 later,
  using an ETag of the entry's version and the viewer's token.
* **Per-template dependency digests** (`ActionView::Digestor`): replaced
  by the digest of `app/` (above).
* **A shared default store**: the memory store with the generation table
  is faster and, for these uses, just as correct (above).
* **memcached, `delete_matched`, cache namespaces per call, compression
  options, `ActiveSupport::Notifications` cache events**: nothing in Rusp needs them yet. Telemetry
  already records hits and misses.

## Cost when unused

The memory store is created at boot with no table. `rusp build` maps the
generation table only for apps that call `Rusp.cache`, use a `cache` block
or render `cached: true`. The SQLite and Redis stores are compiled in only
when `config/app.rb` names them. On the request path, an app that doesn't
cache pays one hash lookup per collection render (is `cached:` given?).
Nothing else changed.

Measured on the page benchmark app (which doesn't cache), master b3d1d36
against this work, one process, 3,000 requests per cell, three alternating
rounds (best of three):

| | instructions / request | allocations / request |
|---|--:|--:|
| page HTML, before | 385.2 k | 22 objects + 5 strings |
| page HTML, after | 386.3 k | 22 objects + 5 strings |
| page JSON, before | 390.3 k | 24 objects + 9 strings |
| page JSON, after | 386.7 k | 24 objects + 9 strings |

Throughput at 64 connections was the same within the noise of a machine
at load average 160-200 (median of three, HTML 27.6 k before / 30.8 k
after req/s, JSON 31.9 k / 33.2 k; server CPU about 50 µs a request on
both).
