# bench/fresh: the app every server implements

The Rusp app in `bench/fresh/app` (made with `rusp new`, one scaffolded
resource, one channel) defines it; the rivals (C, Rust, Go, Bun, Node,
Phoenix) implement the same routes, SQL, SQLite file and WebSocket protocol.
Rival code lives in `bench/fresh/rivals/<name>/` and is never committed.

## Process

* Port from `PORT`, database file from `DATABASE_PATH` (an existing SQLite
  file, seeded by `bench/fresh/seed.sh`: table `items`, 1,000 rows).
* Listen on 127.0.0.1 (or 0.0.0.0). Production settings, logging off (or
  to a level that logs nothing per request).
* Use the machine the way that ecosystem's production setup does (every
  core where it is idiomatic).
* Every connection: `PRAGMA journal_mode = WAL`, `PRAGMA synchronous = NORMAL`,
  `PRAGMA foreign_keys = ON`, busy timeout 5,000 ms. Prepared statements.

## HTTP (HTTP/1.1, keep-alive)

`GET /items/:id.json` -> 200, `Content-Type: application/json` (charset optional)

    SELECT "items".* FROM "items" WHERE "items"."id" = ? LIMIT 1

Body (no spaces, this key order): `{"id":1,"name":"item 1","qty":1}`.
A missing id: 404 (any body).

`GET /items/:id` -> 200, `Content-Type: text/html; charset=utf-8`, same query,
body exactly (name HTML-escaped: `& < > " '`), ending in a newline:

    <!doctype html>
    <html lang="en">
    <head>
      <meta charset="utf-8">
      <title>Items</title>
    </head>
    <body>
    <h1>Item 1</h1>
    <dl>
      <dt>Name</dt><dd>item 1</dd>
      <dt>Qty</dt><dd>1</dd>
    </dl>

    </body>
    </html>

`POST /items.json` with `Content-Type: application/json`, body
`{"item":{"name":"n123","qty":7}}` -> 201, JSON body of the new row
`{"id":1001,"name":"n123","qty":7}`.

`POST /items` with `Content-Type: application/x-www-form-urlencoded`, body
`item%5Bname%5D=n123&item%5Bqty%5D=7` (i.e. `item[name]=n123&item[qty]=7`)
-> 303 with `Location: /items/1001` (absolute `http://host/items/1001` is
fine too), empty or tiny body.

Both POSTs: name must be present and non-empty, else 422. The insert, in
one transaction, with both timestamps set to the current UTC time as
`YYYY-MM-DD HH:MM:SS.ffffff`:

    INSERT INTO "items" ("name", "qty", "created_at", "updated_at") VALUES (?, ?, ?, ?)

The load generator sends `Sec-Fetch-Site: same-origin` on POSTs (Rusp's
forgery protection accepts it); rivals may ignore it.

## WebSocket: `GET /cable`, Action Cable protocol (`actioncable-v1-json`)

Client offers `Sec-WebSocket-Protocol: actioncable-v1-json, actioncable-unsupported`;
the server answers 101 with `Sec-WebSocket-Protocol: actioncable-v1-json`.
All frames are text (JSON), server frames unmasked.

1. On open the server sends `{"type":"welcome"}`.
2. Client: `{"command":"subscribe","identifier":"{\"channel\":\"RoomChannel\"}"}`
   (the identifier is a JSON string holding JSON). Server:
   `{"identifier":"{\"channel\":\"RoomChannel\"}","type":"confirm_subscription"}`.
   The subscriber joins the one stream `"room"`. Another channel name:
   `{"identifier":...,"type":"reject_subscription"}`.
3. Client: `{"command":"message","identifier":"{\"channel\":\"RoomChannel\"}","data":"{\"action\":\"echo\",\"t\":123,\"s\":0}"}`
   `data` is a JSON string; parse it. Its `action`:
   * `echo`: reply to the sender only:
     `{"identifier":"{\"channel\":\"RoomChannel\"}","message":{"action":"echo","t":123,"s":0}}`
     (`message` is the data object, re-serialized or copied).
   * `broadcast`: send the same shape (`"message":` the data object) to every
     subscriber of `"room"`, the sender included, across all of the
     server's threads/processes.
4. The server sends `{"type":"ping","message":<unix seconds>}` every 3 s to
   every connection (what Action Cable does; optional for rivals).

## Load generator

`bench/fresh/bin/fload` (source `bench/fresh/loadgen/fload.c`;
`cc -O2 -pthread -o bench/fresh/bin/fload bench/fresh/loadgen/fload.c`).

    fload http   -addr 127.0.0.1:PORT -c 64 -d 5 -w 1 -path '/items/{id}.json'
    fload http   -addr ... -path '/items/{id}'
    fload http   -addr ... -method POST -path /items.json -ctype application/json \
                 -body '{"item":{"name":"n{n}","qty":{id}}}' -H 'Sec-Fetch-Site: same-origin'
    fload http   -addr ... -method POST -path /items -ctype application/x-www-form-urlencoded \
                 -body 'item%5Bname%5D=n{n}&item%5Bqty%5D={id}' -H 'Sec-Fetch-Site: same-origin'
    fload echo   -addr ... -c 1000
    fload fanout -addr ... -c 1000 -inflight 8
