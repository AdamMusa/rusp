# Campfire on Facet

Basecamp's [ONCE Campfire](https://github.com/basecamp/once-campfire) (group chat: rooms, direct
pings, rich-text messages, boosts, mentions, attachments, search, bots and webhooks, unread
tracking, presence and typing over WebSockets) rebuilt as a Facet app, against the same
database, files and sessions as the Rails app and Basecamp's ports:

- **Data**: once-campfire's SQLite schema (90b3300), table for table; the one migration
  carries Rails' version numbers, so either app opens the other's database.
  `CAMPFIRE_STORAGE_PATH` (default `storage`) holds `db/production.sqlite3` and Active
  Storage's Disk files in `files/`.
- **Tokens**: `Facet::RailsCompat.enable!("campfire")` makes signed cookies, signed ids,
  GlobalIDs and Turbo stream names Rails' own, so a `session_token` cookie, avatar URL,
  transfer link or mention made by the Rails app works here and back (same
  `SECRET_KEY_BASE`).
- **Frontend**: the Rails app's (Turbo, Stimulus, Lexxy, Action Cable client), see
  `frontend/README.md`.
- **Speed**: authentication and membership are checked on every request; the room page, a
  page of messages, the sidebar and search results come from `Facet::PageCache` (whole
  responses, plain and gzip, per worker, valid while `Facet::DB.version` has not moved), and
  each message's markup from a per-worker fragment cache.

```sh
ruby script/build_assets.rb       # once: the frontend, from a precompiled once-campfire checkout
../../bin/facet build             # bin/campfire
SECRET_KEY_BASE=... CAMPFIRE_STORAGE_PATH=/var/campfire PORT=3000 bin/campfire
```

Open `/first_run` on an empty database. Gates and benchmarks: `bench/campfire/`.
