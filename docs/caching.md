# Caching

Rusp has four caches. Each one sits at its own layer, and an app pays only
for the ones its code uses:

| Layer | API | Invalidated by | Lives in |
|---|---|---|---|
| Whole responses | `cache_page(key)` | any commit to the database (`Rusp::DB.version`) | each worker's memory, plain and gzip copies |
| View fragments | `<% cache record do %>`, `render ..., collection:, cached: true` | the records' `cache_version` (updated_at), touch cascades | `Rusp.cache` |
| Values | `Rusp.cache.fetch(key, expires_in:, version:, race_condition_ttl:)` | expiry, versions, explicit write/delete | `Rusp.cache`: memory (default), `:sqlite`, `:redis` |
| The browser | `fresh_when`, `stale?`, `expires_in` | ETag / Last-Modified | the client |

This page covers the model, what each piece does, what changes because
every app runs as forked workers, and what was considered and left out.

## The model

**Keys name what a cache depends on; versions say whether a copy is still
current.** A record's `cache_key` is `"posts/5"`. Its `cache_version` is
its `updated_at` to the microsecond (`"20261225153012123456"`). A fragment is
stored under the key and checked against the version, so an edit makes the
next render miss and overwrite the same entry (a recyclable key). Old
versions don't pile up in a bounded store and push out live entries.

**Timestamps are microseconds.** Rusp used to store `updated_at` to the
second, so two saves in the same second gave one version: a fragment
rendered between them was served after the second save until some later
edit. `created_at`, `updated_at` and `touch` now store `%6N`. Rows stored
to the second still read, sort and compare correctly next to them
(`"10:00:00"` reads as `.000000`). PostgreSQL and MySQL columns were already `timestamp(6)` /
`datetime(6)`.

**Nesting and touch cascades.** With `belongs_to :room,
touch: true`, a new message moves the room's `updated_at`, so the room's
outer block renders again. The inner blocks of unchanged messages still
come from the cache.

```erb
<% cache @room do %>
  <h1><%= @room.name %></h1>
  <%= render partial: "messages/message", collection: @messages, cached: true %>
<% end %>

<%# messages/_message.html.erb %>
<% cache [message, "presentation-v3"] do %> ... <% end %>
```

`cached: true` looks up every item of the collection at once (one
round trip with a shared store) and renders only the misses.

A fragment's key also holds:

* **a digest of `app/`**, computed at build time. A shared store outlives
  the processes, so without it a deploy that changes a template or a
  helper would serve fragments rendered by the old code. Digesting the
  whole of `app/`, rather than each template and the partials it renders,
  is simpler and also covers helpers and models, which shape the output
  too. The cost is that a deploy which changes anything
  under `app/` starts the shared store cold. The memory store is new
  after every deploy anyway.
* the template and line of the block, and the locale.

## Never one viewer's data for another

* **Fragments.** A key that doesn't name the viewer is the app's choice,
  and that is right for markup every viewer shares. One thing in shared
  markup belongs to a single viewer: the CSRF token of a form. Rusp cuts
  the session's token out of a fragment before keeping it and puts the
  current viewer's token back on every hit. A form inside a cached block
  therefore works for everyone and never hands one session's token to
  another (`test/views_feature_test.rb`).
* **ETags.** `fresh_when` and `stale?` mix the session's contents into the
  ETag (the signed-in user, the CSRF token, a pending flash). Two people
  sharing one browser never get a 304 for each other's copy. A sign-in,
  sign-out or flash also changes the ETag. A request without a session
  gets the shared ETag (`test/http_feature_test.rb`).
* **Pages.** `cache_page` keeps nothing that sets a cookie or shows a
  flash while it renders, and it handles the CSRF token itself (see
  `lib/rusp/controller/page_cache.rb`).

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
workers serving the old value. Rusp fixes this with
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

## The value API

The same on every store:

```ruby
Rusp.cache.fetch("stats", expires_in: 60) { expensive }
Rusp.cache.fetch(post.cache_key, version: post.cache_version) { render_card(post) }
Rusp.cache.fetch("report", expires_in: 300, race_condition_ttl: 10) { slow_query }
Rusp.cache.fetch("k", force: true) { ... }          # recompute and store
Rusp.cache.fetch("k", skip_nil: true) { maybe }     # nil is not kept (by default it is)
Rusp.cache.read("k", version: "3") / write("k", v, expires_in: 60, version: "3")
Rusp.cache.read_multi("a", "b")                     # {"a" => 1} (hits only)
Rusp.cache.write_multi({ "a" => 1, "b" => 2 }, expires_in: 60)
Rusp.cache.fetch_multi("a", "b") { |key| compute(key) }   # every key; misses computed and kept
Rusp.cache.increment("hits") / decrement / delete / exist? / clear
```

**`race_condition_ttl`** matters more in Rusp than in a threaded server.
A worker is one event loop. A slow recomputation blocks that worker, and
when a hot entry expires, every worker that sees the expiry at once
recomputes it. All W event loops then stall together. With
`race_condition_ttl:` the first process to see the expired entry pushes
its expiry ahead (SQLite: one `UPDATE ... WHERE expires_at = <old>` that
only one process can win; Redis: `SET NX`) and recomputes. The others go
on answering the old value for that long. Within one worker requests run
one at a time, so the memory store has no race to cover and ignores the
option.

## HTTP caching

```ruby
fresh_when @post                      # ETag from the record; Last-Modified from updated_at
fresh_when @messages                  # a list: every record, Last-Modified = newest
return unless stale?(etag: @user)     # records are fine as etag:
expires_in 30.minutes, public: true, stale_while_revalidate: 1.week
```

The ETag covers what is given, the build digest (a deploy that changes a
template is never answered 304) and the session (above). `expires_in`
takes `public`, `must_revalidate`, `immutable`, `stale_while_revalidate`
and `stale_if_error`.

## `cache_page`, and what stayed Rusp's own

`cache_page` is Rusp's largest win on read-heavy pages. A hit runs the
before_actions (authentication and authorization stay per request), skips
the queries and the render, and sends a precompressed gzip copy. It is
invalidated by `PRAGMA data_version` plus the connection's own change
count, which notices a commit by any worker and by any other program,
without the app declaring anything. It stays as it is.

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
* **Per-template dependency digests**: replaced by the digest of `app/`
  (above).
* **A shared default store**: the memory store with the generation table
  is faster and, for these uses, just as correct (above).
* **`delete_matched`, cache namespaces per call, compression options,
  instrumentation hooks**: nothing in Rusp needs them yet. Telemetry
  already records hits and misses.

## Cost when unused

The memory store is created at boot with no table. `rusp build` maps the
generation table only for apps that call `Rusp.cache`, use a `cache` block
or render `cached: true`. The SQLite and Redis stores are compiled in only
when `config/app.rb` names them. On the request path, an app that doesn't
cache pays one hash lookup per collection render (is `cached:` given?).
Nothing else changed.
