# Room page workload: specification

A realistic server-rendered page, modelled on ONCE Campfire's room view:
two indexed SQLite queries (room, then the newest 40 messages joined with
their authors), HTML escaping of user content, and a 22.5 KB HTML document.
A JSON variant returns the same rows. Every implementation must produce
**byte-identical bodies**; `bench/page_run.rb` checks this before it times
anything and reports a server whose output differs as INVALID.

## Database

`ruby bench/page/seed.rb [path]` (CRuby + the `sqlite3` gem) creates
`bench/page/campfire.sqlite3` deterministically (no randomness, no clock:
the file is byte-identical on every run). WAL journal mode, ANALYZEd.

```sql
CREATE TABLE users    ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "name" TEXT NOT NULL,
                       "created_at" TEXT NOT NULL, "updated_at" TEXT NOT NULL);
CREATE TABLE rooms    ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "name" TEXT NOT NULL,
                       "created_at" TEXT NOT NULL, "updated_at" TEXT NOT NULL);
CREATE TABLE messages ("id" INTEGER PRIMARY KEY AUTOINCREMENT,
                       "room_id" INTEGER NOT NULL REFERENCES rooms(id),
                       "user_id" INTEGER NOT NULL REFERENCES users(id),
                       "body" TEXT NOT NULL,
                       "created_at" TEXT NOT NULL, "updated_at" TEXT NOT NULL);
CREATE INDEX index_messages_on_room_id_and_created_at ON messages(room_id, created_at);
CREATE INDEX index_messages_on_user_id ON messages(user_id);
```

Contents: 60 users, 1 room (`Campfire & Friends <HQ>`), 5,000 messages
(ids 1..5000, all in room 1) with 137–251-character bodies. Timestamps are
`YYYY-MM-DD HH:MM:SS` UTC strings (Facet's/Rails' SQLite format), strictly
increasing with the id. Room name, some user names (`Bobby <Tables>`,
`Zoë "Zed" D'Amato`, `R&D Bot`, …) and many bodies contain `& < > " '`, plus
UTF-8 (é, 日本語, —, 🔥) and text that is already an entity (`&amp;`, which
must come out as `&amp;amp;`).

Servers get the path in the `PAGE_DB` environment variable and open it
**read-only** (they never write; WAL lets every process/thread read
concurrently). The harness sets `PAGE_DB`; the default, relative to the
repository root, is `bench/page/campfire.sqlite3`.

## Queries (per request, no caching of results)

Each request runs both queries; prepared statements may be cached per
connection/thread (that is what every framework does), results may not.

```sql
SELECT id, name FROM rooms WHERE id = ?;
SELECT m.id, m.user_id, u.name, m.body, m.created_at
  FROM messages m JOIN users u ON u.id = m.user_id
 WHERE m.room_id = ?
 ORDER BY m.created_at DESC, m.id DESC
 LIMIT 40;
```

(An ORM is free to express this as `room.messages.includes(:user).order(created_at: :desc, id: :desc).limit(40)`
or as two queries, messages then `users WHERE id IN (...)`; the output must
be the same.) For room 1 the result is message ids 5000, 4999, …, 4961,
newest first.

## Endpoints

| Request | Response |
|---|---|
| `GET /rooms/:id` | 200, `text/html; charset=utf-8`, the page below |
| `GET /rooms/:id/messages.json` | 200, `application/json; charset=utf-8`, the JSON below |
| unknown room id, or any other path | 404 (body not checked) |

`:id` is a decimal integer. Only room 1 exists. Responses carry
`Server`, `Date`, `Content-Type`, `Content-Length` (no chunked encoding),
HTTP/1.1 keep-alive, and must support pipelining.

## Escaping

**HTML** (`h()`), applied to the room name, user names and bodies, exactly
these five replacements and nothing else (this is Rails' `ERB::Util.h` and
`Facet.escape_html`):

| char | becomes |
|---|---|
| `&` | `&amp;` |
| `<` | `&lt;` |
| `>` | `&gt;` |
| `"` | `&quot;` |
| `'` | `&#39;` |

Note that Go's `html.EscapeString`/`html/template` (`&#34;`) and
`Bun.escapeHTML` (`&#x27;`) differ, so the reference servers use their own
five-character escaper.

**JSON strings**: `"` → `\"`, `\` → `\\`, control characters U+0000–U+001F
as `\n` `\r` `\t` `\b` `\f` or `\u00XX`; nothing else is escaped: no `\/`,
no `<` for `<`/`>`/`&` (Go: `SetEscapeHTML(false)`), non-ASCII stays
raw UTF-8. (The data has no control characters or backslashes.)

## HTML page, exactly

`{R}` = h(room name), `{rid}` = room id; per message `{id}`, `{uid}` =
user id, `{U}` = h(user name), `{T}` = created_at verbatim (no characters
needing escapes), `{HM}` = its `HH:MM` (bytes 11–15), `{B}` = h(body).
Every line ends in `\n`, including the last; no other whitespace.

```
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{R} | Campfire</title>
<link rel="stylesheet" href="/assets/campfire.css">
<script src="/assets/campfire.js" defer></script>
</head>
<body>
<header class="room-header">
<h1>{R}</h1>
<nav><a href="/rooms">All rooms</a> <a href="/rooms/{rid}/settings">Settings</a></nav>
</header>
<main id="messages" class="messages" data-room-id="{rid}">
```
then, for each of the 40 messages in query order (newest first):
```
<article class="message" id="message_{id}" data-user-id="{uid}">
<div class="message__meta"><strong class="message__author">{U}</strong> <a class="message__time" href="/rooms/{rid}/messages/{id}"><time datetime="{T}">{HM}</time></a></div>
<div class="message__body">{B}</div>
</article>
```
then:
```
</main>
<form class="composer" action="/rooms/{rid}/messages" method="post">
<textarea name="message[body]" placeholder="Message {R}" rows="1"></textarea>
<button type="submit">Send</button>
</form>
</body>
</html>
```

For room 1 the body is 22,557 bytes (`bench/page/expected/rooms_1.html`).

## JSON, exactly

An array of the same 40 rows in the same order, no whitespace, no trailing
newline, keys in this order:

```
[{"id":5000,"body":"...","created_at":"2026-01-08 21:43:20","user":{"id":30,"name":"..."}},...]
```

Integers are plain decimals. For room 1 the body is 12,249 bytes
(`bench/page/expected/rooms_1_messages.json`).

## Checking an implementation

Golden files for room 1 are committed in `bench/page/expected/`
(regenerate with `ruby bench/page_run.rb -write-expected`):

```sh
ruby bench/page/seed.rb                                       # once
PAGE_DB=$PWD/bench/page/campfire.sqlite3 PORT=8600 build/page &
curl -s localhost:8600/rooms/1 | cmp - bench/page/expected/rooms_1.html
curl -s localhost:8600/rooms/1/messages.json | cmp - bench/page/expected/rooms_1_messages.json
```

The harness does the same and more. The Facet entry runs `build/page`
(override with `FACET_PAGE_BIN=...`) with `PORT=8600` and `PAGE_DB` set:

```sh
ruby bench/page_run.rb -validate-only -only Facet
```

`bench/page_run.rb` renders the expected bodies from the database with a
Ruby reference renderer (`expected_html`/`expected_json` in that file,
the executable form of this document), fetches both endpoints from each
server, then all of them again pipelined on one connection, then a 404 for
room 2, and compares bodies byte for byte. A mismatch prints the first
differing offset with context; the server is reported INVALID and is not
ranked.
