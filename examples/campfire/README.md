# Campfire on Rusp

Basecamp's [ONCE Campfire](https://github.com/basecamp/once-campfire) (group chat: rooms, direct
pings, rich-text messages, boosts, mentions, attachments, search, bots and webhooks, unread
tracking, presence and typing over WebSockets) rebuilt as a Rusp app, against the same
database, files and sessions as the original Campfire app and Basecamp's ports:

- **Data**: once-campfire's SQLite schema (90b3300), table for table; the one migration
  carries the original app's schema version numbers, so either app opens the other's database.
  `CAMPFIRE_STORAGE_PATH` (default `storage`) holds `db/production.sqlite3` and the
  blob files (one per `active_storage_blobs` row) in `files/`.
- **Tokens**: `Rusp::RailsCompat.enable!("campfire")` makes signed cookies, signed ids,
  GlobalIDs and Turbo stream names in the original app's formats, so a `session_token` cookie,
  avatar URL, transfer link or mention made by the original app works here and back (same
  `SECRET_KEY_BASE`).
- **Frontend**: the original app's (Turbo, Stimulus, Lexxy, WebSocket client), see
  `frontend/README.md`.
- **Speed**: authentication and membership are checked on every request; the room page, a
  page of messages, the sidebar and search results come from `Rusp::PageCache` (whole
  responses, plain and gzip, per worker, valid while `Rusp::DB.version` has not moved), and
  each message's markup from a per-worker fragment cache.

```sh
ruby script/build_assets.rb       # once: the frontend, from a precompiled once-campfire checkout
../../bin/rusp build             # bin/campfire
SECRET_KEY_BASE=... CAMPFIRE_STORAGE_PATH=/var/campfire PORT=3000 bin/campfire
```

Open `/first_run` on an empty database. Gates and benchmarks: `bench/campfire/`.

## Results (2026-12-24)

Gates (once-campfire-verification, this app): route contracts preflight PASS on every route;
browser smoke (Playwright) 3/3 on the final build (5/5 on the build before the last merge);
frontend checks (sidebar reload, editor preservation, autocomplete JSON) PASS.

`bench/campfire/compare.rb --apps rusp,go,rust,c --rounds 3 --duration 8`, validated requests
only, median of 3 interleaved rounds, 8-core M2 shared with other work (load average 6-18
during the runs; `bench/lock.sh`). Each server gets `BENCH_CPUS=4`: Rusp 4 workers, Go
`GOMAXPROCS=4`, Rust 4 Tokio threads, C 4 loops. The C port runs on macOS through
epoll-shim (see `bench/campfire/c-macos`), so its numbers here are below its Linux ones.

| req/s (p99 ms) | conc | Rusp | C | Go | Rust |
|---|---:|---:|---:|---:|---:|
| Room page | 64 | **79,814** (2.2) | 31,991 (2.8) | 27,775 (6.6) | 33,128 (4.4) |
| | 1024 | **67,566** (33.9) | 29,775 (53.8) | 22,490 (124) | 27,441 (71.9) |
| Messages page | 64 | **95,728** (2.2) | 30,920 (3.3) | 25,540 (6.9) | 31,916 (4.8) |
| | 1024 | **84,108** (34.3) | 29,185 (65.7) | 21,995 (126) | 26,495 (72.2) |
| Sidebar | 64 | **103,318** (1.4) | 37,050 (2.8) | 28,338 (8.0) | 34,471 (7.4) |
| | 1024 | **94,520** (18.3) | 33,894 (39.2) | 25,491 (128) | 32,945 (72.0) |
| Search | 64 | **99,747** (1.3) | 34,734 (2.7) | 20,647 (18.5) | 39,470 (3.9) |
| | 1024 | **90,560** (26.1) | 32,434 (44.0) | 30,067 (109) | 32,824 (49.2) |
| Post a message | 64 | **5,354** (25.8) | 2,154 (43.3) | 5,072 (57.2) | 3,508 (36.6) |
| | 256 | **5,281** (105) | 1,743 (182) | 4,812 (242) | 3,730 (95.7) |
| | 1024 | **5,379** (7,705) | 1,631 (850) | 4,428 (1,030) | 3,362 (349) |

Posting in the table above ran before this app sent Web Push. Every port queues Campfire's push
work per post: Room::PushMessageJob finds the members' subscriptions and counts each one's
unread rooms for the badge, then each delivery checks the endpoint first. The benchmark points
every endpoint at a closed local port, so no implementation encrypts or sends anything there
(each refuses a non-public or non-vendor endpoint before encrypting). This app now does the
same (Rusp::WebPush; see bench/campfire/README.md for posting with it).

The read rows do the same work; Rusp answers
them from `PageCache` (the C port keeps a response body cache too, `CF_CACHE_BYTES`); with
Rusp's cache off the room page is 6,170 req/s.

CPU per request (ms, 64 clients): room page 0.039 Rusp / 0.133 C / 0.121 Go / 0.086 Rust;
posting 0.278 / 1.572 / 0.501 / 0.875. With 10 posts/s mixed in (`--mixed-write-rate 10`)
Rusp keeps 61-95k req/s on the four read routes against C's 26-35k, Rust's 12-27k and Go's
2-26k. Startup 0.06 s, idle RSS 35 MiB (4 workers), binary 27 MB with every asset inside.

What Rusp still loses: memory under load (posting 600 MiB peak for the 4 workers against
150-250 MiB for Go and Rust; the WebSocket fan-out 2.6 GiB peak against 108-143 MiB), the
posting p99 at 1024 clients (7.7 s: a few connections wait out SYN retransmits while every
worker is busy writing), and the fan-out's delivered messages/s (225 against Rust's 314,
CPU 9.5 against 7.0 us per delivery; latency p50/p99 13/21 ms against 14/26 ms).
