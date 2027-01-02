# Offline support

A Rusp app can keep working when the connection drops: pages and data the
user has seen stay readable, forms and JSON writes made offline wait in an
outbox in the browser, and the outbox syncs by itself when the connection
comes back, without ever creating a record twice. It builds on Rails 8's
progressive web app conventions (`app/views/pwa/manifest.json.erb`,
`app/views/pwa/service-worker.js`, the `/manifest.json` and
`/service-worker` routes) and on what `rusp new` already sets up: import
maps, Stimulus, the cable and Turbo Streams.

```
rusp generate pwa            # or: rusp generate offline
```

| Part | Where |
|---|---|
| Reading offline: a service worker that caches the app's assets (by their fingerprinted names), the pages and the JSON a user visits, with a strategy per route | `app/views/pwa/service-worker.js`, `app/javascript/offline_config.js`, Rusp's runtime (`lib/rusp/assets/rusp-offline.js`) |
| Writing offline: forms (plain or Turbo) and `fetch` writes made offline go into an outbox in IndexedDB; optimistic rows where a form asks for them | the service worker; `outbox_controller.js` |
| Syncing: on the `online` event, through Background Sync where the browser has it, with retries and backoff otherwise, and a "Sync now" button | the runtime |
| Idempotency keys: every queued write carries one; the server runs each key once and answers repeats with the kept response | `Rusp.offline` (`lib/rusp/offline`, the key table in C) |
| Conflicts: optimistic locking (`lock_version`) or an `updated_at` precondition; a 409 with the current record; a conflict handler the app can override | `ApplicationController`, `offline_config.js` |
| Other tabs and devices refresh after a sync | a Turbo Stream `refresh` on the `rusp:offline` stream |

## The blog, offline

A blog whose posts can be written on a train:

```
rusp new blog && cd blog
bin/rusp generate scaffold Post title:string body:text lock_version:integer
bin/rusp generate pwa
```

`lock_version` turns on optimistic locking for posts (it is what conflict
detection rests on: [Conflicts](#conflicts)). The scaffold made it a number
field; make it hidden, and tell the form what an offline write looks like:

```erb
<%# app/views/posts/_form.html.erb %>
<%= form_with model: form, data: { offline_redirect: posts_path, offline_target: "posts", offline_template: "post_pending" } do |f| %>
  <%= f.errors %>
  <%= f.hidden_field :lock_version %>
  ...
```

and give the index the row to show until the server has the post:

```erb
<%# app/views/posts/index.html.erb %>
<tbody id="posts">
  ...
</tbody>
<template id="post_pending"><tr><td>{{title}}</td><td>{{body}}</td><td>waiting to sync</td></tr></template>
```

Build and run it (`rusp check --fix`, then `bin/rusp server`, or `bin/rusp build`
and `bin/blog`), open <http://localhost:3000/posts>, and open
`/posts/new` once so the service worker has both pages. Then:

1. In the browser's devtools, Network, choose **Offline**. The page dims
   and the indicator at the bottom says *Offline*.
2. Click **New post**, write a title, **Create Post**. The form came from
   the cache; the write goes to the outbox, the browser lands on `/posts`
   (the form's `data-offline-redirect`) and the post is there in italics,
   *waiting to sync*. The indicator says *Offline · 1 change waiting to
   sync*. The server has not seen it.
3. Choose **No throttling** again. The page hears `online`, sends the
   outbox (with the write's `Idempotency-Key`), and reloads: the post is a
   real row now, created once. Another tab open on `/posts` reloads too:
   the server told it on the `rusp:offline` stream.

`test/browser/offline.mjs` does exactly this in a headless browser
([Testing](#testing)).

## What the generator writes

| File | What it is |
|---|---|
| `app/views/pwa/manifest.json.erb` | the web app manifest, a template like any other (`<%= asset_path "icon.svg" %>` gives the fingerprinted icon; its output is not HTML-escaped) |
| `app/views/pwa/service-worker.js` | the app's service worker: one line, `RuspOffline.serviceWorker(self.RUSP_OFFLINE_CONFIG)`, then room for handlers of its own (push) |
| `app/javascript/offline_config.js` | the one config: caching per route, pages to keep, the outbox's settings, the conflict handler |
| `app/javascript/controllers/outbox_controller.js` | the indicator and "Sync now" (Stimulus); the work is `RuspOffline.page` |
| `config/initializers/offline.rb` | `Rusp.offline`: the server side (idempotency keys, the batch endpoint, change broadcasts) |
| `config/routes.rb` | `get "/manifest.json", to: "rusp/pwa#manifest", as: :pwa_manifest`, `get "/service-worker", to: "rusp/pwa#service_worker", as: :pwa_service_worker`, and `cable "/cable"` when missing |
| `config/importmap.rb` | `pin "rusp-offline", to: "rusp-offline.js"` (vendored with Rusp) and `pin "offline_config"` |
| `app/views/layouts/application.html.erb` | in `<head>`: the manifest link, `turbo_stream_from "rusp:offline"` (and `rusp_javascript_tag` when Turbo is not on the page); first in `<body>`: the indicator |
| `app/controllers/application_controller.rb` | `rescue_from Rusp::StaleObjectError, with: :render_offline_conflict` (once the app has models) |
| `app/assets/stylesheets/application.css` | the indicator's and the pending rows' styles |

Running it again changes nothing. The routes are the Rails 8 ones with
Rusp's controller; `"rails/pwa#manifest"` and `"rails/pwa#service_worker"`
(the lines of an app moved from Rails) name the same controller.

`/service-worker` is served with `Cache-Control: no-cache`. Its body is the
list of the app's CSS, JavaScript, fonts and icons by their fingerprinted
names, `importScripts` of Rusp's runtime (fingerprinted too), the config,
then `app/views/pwa/service-worker.js`. Any deploy that changes an asset
changes those bytes, so browsers install the new worker on their next
visit; it takes over at once (`skipWaiting`, `clients.claim`).

## Reading offline

Every GET from the page goes through the service worker, which picks a
strategy by the first rule in `routes` that matches, then Rusp's own:

```js
// app/javascript/offline_config.js
export default {
  routes: [
    { match: "/admin", strategy: "network-only" },
    { match: { accept: "text/html" }, strategy: "network-first", timeout: 3000 },
    { match: { accept: "application/json" }, strategy: "stale-while-revalidate" },
    { match: /^\/reports\//, strategy: "cache-first", maxEntries: 20 },
  ],
  precache: ["/"],
  offlinePage: null,
  ...
}
```

| Strategy | Online | Offline |
|---|---|---|
| `network-first` | the network; the copy kept is refreshed. If no answer comes within `timeout` ms (default 4000), a kept copy is shown while the network finishes | the kept copy |
| `cache-first` | the kept copy, else the network | the kept copy |
| `stale-while-revalidate` | the kept copy at once, refreshed in the background (the network when there is none) | the kept copy |
| `network-only`, `cache-only` | only that | |

A `match` is a path prefix, a RegExp over the path, a function
`(url, request)`, or `{ accept, path }`. After the app's rules come Rusp's:
fingerprinted names (`/app-1f2e3d4c5b6a7980.css`) and `/assets/`
cache-first, pages (`Accept: text/html`, navigations, Turbo visits)
network-first, `*.json` and `Accept: application/json` stale-while-revalidate,
other static files cache-first. Anything else, every other origin and the
cable are left alone. Kept copies live in three caches (`rusp-assets`,
`rusp-pages`, `rusp-data`), each holding the 200 latest entries unless a
rule says `maxEntries`; responses marked `Cache-Control: no-store` are never
kept. A page never visited shows `offlinePage` if the app has one (an
embedded `public/offline.html` in `precache`), else a short "You are
offline" page that reloads when the connection is back.

While offline (the browser says so, or the service worker cannot reach the
server), `<html>` has a `data-offline` attribute and the indicator shows.

The pages kept are the signed-in user's. Call `RuspOffline.clear()` when
the user signs out (it empties the caches and the outbox), and list
private paths that must never be kept as `network-only`.

## Writing offline

A POST, PUT, PATCH or DELETE from the page to the app goes through the
service worker too. It gives the write an `Idempotency-Key` (a fresh UUID,
or the one the request carries) before the first attempt, so that a write
whose answer was lost on the way is never run twice. When the network
fails, the write -- its method, URL, the headers that matter (content type,
`Accept`, the CSRF token), its body (form fields and files included) -- goes
into the outbox, IndexedDB's `rusp-offline` database, and the page gets:

* a plain form: a redirect to the form's `data-offline-redirect` (else back
  to the page it came from), served from the cache;
* a Turbo form: an empty Turbo Stream answer with an `X-Rusp-Queued`
  header; the outbox controller resets the form and visits
  `data-offline-redirect`;
* `fetch` and JSON: `202 Accepted`, `{"queued": true, "id": ..., "idempotency_key": ...}`
  and the `X-Rusp-Queued` header.

Writes to `outbox.exclude` (and to the batch endpoint) are never queued;
send `X-Rusp-Outbox: off` with a write that must not be.

**Optimistic rows.** A form opts in with `data-offline-target` (the id of
the element to add to) and `data-offline-template` (the id of a
`<template>`); `data-offline-position="prepend"` puts the row first. While
the write waits, every page that has both elements shows the template with
`{{field}}` filled in from the form (`{{title}}` reads `post[title]`; values
are HTML-escaped), marked `data-outbox-id` and the `outbox-pending` class.
The rows go when the write is synced (the page then reloads with the real
one) or dropped. `data-offline-label` names the write in messages.

## Syncing

The outbox is sent, oldest first:

* when the page hears `online`;
* by Background Sync where the browser has it (the service worker
  registers `rusp-outbox` when it queues a write; the browser wakes it
  when the connection is back, even with no tab open);
* otherwise with retries: after a failed attempt the page tries again in
  `retry.base` ms, doubling up to `retry.max` (2 s to 5 min by default, with
  jitter), checks every 30 s while writes wait, and when the tab comes back
  to the front;
* when the user presses **Sync now** (`data-action="outbox#sync"`);
* before any new write, so the server sees writes in the order they were
  made.

Only one sync runs at a time across the tabs and the service worker (Web
Locks). Consecutive writes with text bodies go together to the batch
endpoint (`outbox.syncPath`, `/rusp/sync`); writes with files go one by
one. The page sends its current CSRF token with them (the one kept with a
write can be older than the session's).

| Answer | What happens to the write |
|---|---|
| 2xx, 3xx | done: removed; the page reloads (`Turbo.visit(location, { action: "replace" })` with Turbo) unless the user is typing; `rusp:offline:synced` fires first (call `preventDefault()` to stay) |
| 409 | a conflict ([Conflicts](#conflicts)) |
| 401, 403, a refused CSRF token | kept; sync stops and the indicator asks the user to sign in again |
| 408, 425, 429, 5xx, no answer | kept; retried later |
| other 4xx (422 validation errors, 404) | kept as *failed*: the indicator counts them; **Discard** drops them |

Writes made with a session that ended meanwhile need the user to sign in
again; nothing is lost in between.

## Idempotency keys

`Rusp.offline` (in `config/initializers/offline.rb`) runs every POST, PUT,
PATCH or DELETE that carries an `Idempotency-Key` header once:

```ruby
Rusp.offline                                      # the defaults:
Rusp.offline ttl: 86_400, sync: "/rusp/sync", broadcast: "rusp:offline",
             slots: 4096, response_bytes: 8192, batch: 100, idempotency: true
```

* The first request with a key claims it and runs; its response (status,
  headers but cookies, body) is kept for `ttl` seconds.
* A request repeating the key while the first runs gets `409` with
  `Retry-After: 1`; after it, the kept response, with
  `Idempotent-Replayed: true`, without running anything.
* A request under a used key that is not the same request (method, target,
  `Authorization` and body differ) gets `422`.
* Responses of 500 and above and 429s are not kept, nor requests the server
  parks to retry: the key can run again. A conflict's 409 is kept like any
  other answer.

The keys live in a table in memory shared by every worker (mapped before
they fork), written in C (`lib/rusp/offline/idempotency.rb`): a claim is a
lock, a scan of eight slots and a copy. `slots` entries
(`RUSP_IDEMPOTENCY_SLOTS`) keep `response_bytes` each
(`RUSP_IDEMPOTENCY_BYTES`); a longer response keeps its status and headers,
and its replay has an empty body and `X-Rusp-Replay-Truncated: 1`. A new key
takes a free or expired slot, else the kept response that expires first;
keys still running are never evicted (when all eight of a set run, the next
key there gets `503` and `Retry-After: 1`). The table lives as long as the
server process: a restart forgets the keys. Settings: [settings.md](settings.md#jobs-mail-storage-cache).

Any client can use the keys, not only the outbox: a mobile app or a
payment form sends `Idempotency-Key: <uuid>` and may retry freely.

**The batch endpoint.** `POST /rusp/sync` (`sync:`) with

```json
{"requests": [{"id": "1", "method": "POST", "url": "/posts", "idempotency_key": "...",
               "headers": {"content-type": "application/x-www-form-urlencoded", "accept": "text/html"},
               "body": "authenticity_token=...&post%5Btitle%5D=Hi"}]}
```

runs each request in turn through the whole app (middleware, routing, CSRF,
the action, the key table) with the batch's cookies, and answers
`{"results": [{"id", "status", "location", "content_type", "body", "replayed"}]}`
(statuses as strings; a body past 64 KB is cut). Only POST, PUT, PATCH and
DELETE to paths of the app; at most `batch` requests. It is no way around
CSRF: each request is checked as if it had come alone.

## Conflicts

A replayed write may find the record changed since the page that made it
was rendered. Rusp detects it with one of two preconditions:

1. **`lock_version`** (optimistic locking, preferred). A model with a
   `lock_version` integer column is locked: every update and destroy checks
   that the row's version is the one the record was read with, then
   increments it; otherwise it raises `Rusp::StaleObjectError`. The version
   travels with the write: `<%= f.hidden_field :lock_version %>` in the form
   (and `:lock_version` permitted), or the `lock_version` attribute a JSON
   client read.
2. **`updated_at`**, for models without the column. The client sends the
   `updated_at` it saw as `_updated_at` (`<%= offline_fields(@post) %>`
   writes it, or the `lock_version` field when the model has one), and the
   action asks before writing:

   ```ruby
   def update
     return if offline_conflict?(@post)
     ...
   ```

   The two times match to the precision both carry.

A conflict is answered `409`: for a replay (`X-Rusp-Replay`) or a JSON
client

```json
{"error": "conflict", "message": "The record was changed by someone else; your update was not applied.",
 "status": 409, "record": {"id": 5, "title": "Their title", "lock_version": 3, ...}}
```

with the record as it is now (`null` once it is deleted), and a short HTML
page otherwise. `rescue_from Rusp::StaleObjectError, with: :render_offline_conflict`
(the generator adds it) makes the first; `offline_conflict?` renders the
same.

On the page, each conflict goes to `onConflict` in the config:

```js
onConflict(conflict) {
  // conflict: { id, label, method, url, fields (what was sent), server (the record now), message }
  if (conflict.server && conflict.server.title === conflict.fields["post[title]"]) return "server"
  return confirm(`"${conflict.label}" changed meanwhile. Overwrite it with yours?`) ? "client" : "server"
}
```

* `"server"` (the default): the write is dropped, the server's version
  stays, and the indicator tells the user (*"Hi" was changed by someone else
  meanwhile; their version was kept*).
* `"client"`: the write is sent again over the server's version: its
  `lock_version` fields become the server's, with a new key.
* `"keep"`: it stays in the outbox as a conflict until the app calls
  `RuspOffline.resolve(id, "server" | "client")`.

A `rusp:offline:conflict` event fires on `document` first; calling
`preventDefault()` there leaves the conflict to the app the same way.

The rules, in short: the server is the authority; a write applies only to
the version it was made from; nothing is merged field by field; and the
user is told whenever their change was not applied.

## Other tabs and devices

After a replayed write succeeds (a request with `X-Rusp-Replay`, one per
batch), the server broadcasts a Turbo Stream `refresh` on `broadcast:`
(`rusp:offline`). Every page subscribed with
`<%= turbo_stream_from "rusp:offline" %>` (the generator puts it in the
layout) reloads: Turbo does it when it is on the page, `rusp.js` otherwise.
That needs the cable (`cable "/cable"`). Set `broadcast: ""` to turn it
off, or another stream name to scope it (the layout's `turbo_stream_from`
must name the same one).

## Only when used

The offline layer is compiled into an app only when it has
`app/views/pwa/service-worker.js` or `manifest.json.erb`, or calls
`Rusp.offline` (`RUSP_OFFLINE=1` forces it). Another app's binary is the
same byte for byte as without it: nothing of `lib/rusp/offline` is loaded,
and the runtime is embedded only when the import map pins it. The page
side is about 34 KB of JavaScript before compression, loaded with the
outbox controller.

## The JavaScript API

`import "rusp-offline"` defines `window.RuspOffline` (the service worker
gets it through `importScripts`):

| | |
|---|---|
| `RuspOffline.serviceWorker(config)` | in the service worker: caching, the outbox, Background Sync |
| `RuspOffline.page(config, { render, notify, synced })` | on the page: returns the outbox's handle (`sync()`, `discardFailed()`, `stop()`); `render(state)` gets `{ online, pending, failed, conflicts, syncing, message }` |
| `RuspOffline.replay()` | sends the outbox now |
| `RuspOffline.resolve(id, choice)` | settles a kept conflict |
| `RuspOffline.outbox` | `all()`, `get(id)`, `put(entry)`, `remove(id)`, `clear()` |
| `RuspOffline.on(fn)` | messages from every tab and the worker: `queued`, `synced`, `conflict`, `failed`, `replayed`, `network` |
| `RuspOffline.clear()` | empties the outbox and the caches (sign-out) |

## Testing

* `ruby test/unit_framework_test.rb -n /Idempotency\|OfflineAnswers/`: the
  key table (claims, kept responses byte for byte, mismatches, expiry, a
  dead worker's claim, long responses, full sets, eviction) and the
  middleware's answers.
* `ruby test/offline_feature_test.rb`: `rusp new`, a scaffold with
  `lock_version`, `rusp generate pwa`, a release build on two workers, then
  over HTTP: the PWA files; a write repeated under one key, sent at once
  from twelve connections, reused for another body; stale updates (409 with
  the current record, kept under its key); the batch endpoint with
  duplicates, a conflict and refused requests, sent twice. Last, the
  browser test below.
* `node test/browser/offline.mjs --url http://127.0.0.1:PORT` against a
  running app built that way: a headless Chromium goes offline (the
  devtools network emulation, for the page and its service worker), creates
  a post, checks the optimistic row, the indicator and that the server has
  nothing yet, comes back online, and checks the post exists once, the page
  shows it, a second tab refreshed, and a write sent twice under one key is
  created once; then it edits a post offline while the server's copy
  changes, and checks the replay's conflict keeps the server's version and
  tells the user. It needs Node 22 or later and a Chromium: `--chrome PATH`,
  `$CHROME`, the headless shell of a Playwright install
  (`~/Library/Caches/ms-playwright`, `~/.cache/ms-playwright`) or Google
  Chrome. It uses no package and downloads nothing; without a browser it
  exits 2 and the feature test skips it.

## Limits

* The outbox replays the write as it was made: a form for a record created
  offline cannot yet point at that record (there is no id until the server
  makes one). Writes that depend on one another should go in one request.
* Single-file apps (`rusp build app.rb`) have no `app/views/pwa`; call
  `Rusp.offline` for the server side.
* `rusp convert` leaves a Rails app's `app/views/pwa` out (its service
  worker knows nothing of the outbox); run `rusp generate pwa` in the
  converted app and move any handlers of its own into the new file.
