# CRUD workload: specification

A JSON API over one resource, written the way a Rails app writes it
(`resources :articles`, `validates`, `belongs_to`): list with pagination
and each article's author, show, create with validation, update, destroy,
against one SQLite file in WAL mode that every server **writes** to. The
load is a mix of reads and writes on keep-alive connections. Every
implementation must produce **byte-identical bodies** (timestamps the
server sets are matched by format and clock, see below); `bench/crud_run.rb`
runs a scripted sequence of requests against each server before it times
anything and reports a server whose responses differ as INVALID.

## Database

`ruby bench/crud/seed.rb [path]` (CRuby + the `sqlite3` gem) creates
`bench/crud/seed.sqlite3` deterministically (no randomness, no clock; the
same LCG as `bench/page/seed.rb`). WAL journal mode, ANALYZEd. The harness
never lets a server touch that file: before validating a server, and again
before timing it, it copies it to a working file (`bench/crud/work-<port>.sqlite3`,
`-wal`/`-shm` removed) and passes that path in `CRUD_DB`. So every server
starts from exactly the same state.

```sql
CREATE TABLE "authors"  ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "name" varchar NOT NULL,
                         "created_at" datetime NOT NULL, "updated_at" datetime NOT NULL);
CREATE TABLE "articles" ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "title" varchar(200) NOT NULL, "body" TEXT,
                         "author_id" INTEGER NOT NULL REFERENCES "authors"("id") ON DELETE CASCADE,
                         "published" BOOLEAN NOT NULL DEFAULT 0,
                         "created_at" datetime NOT NULL, "updated_at" datetime NOT NULL);
CREATE INDEX "index_articles_on_author_id" ON "articles" ("author_id");
CREATE TABLE schema_migrations (version INTEGER PRIMARY KEY);  -- Facet's; marks bench/crud-facet's migrations as applied
```

This is the DDL `bench/crud-facet/db/migrate` produces. Contents: 50
authors (ids 1–50; some names contain `" ' < > & \` and UTF-8, e.g. id 3
`Zoë "Zed" D'Amato`, id 17 `back\slash "Quote" Smith`), 10,000 articles
(ids 1–10,000; 20–90-byte titles, 100–400-byte bodies, every 50th body
NULL, ~75% published). `published` is stored as 0/1. Timestamps are
`YYYY-MM-DD HH:MM:SS` UTC strings (Facet's and Rails' SQLite text form);
seeded ones are in 2024.

Connection settings every server uses: WAL (already set in the file),
`synchronous = NORMAL`, `foreign_keys = ON`, a busy timeout of at least
5,000 ms. Each write is committed before its response is sent. How each
server holds its connections (per worker process, per thread, a pool) is
its own idiomatic choice and is documented in `docs/benchmarks.md`.

Ids come from `AUTOINCREMENT`, so they are never reused: on the fresh file
the first created article is 10,001, the next 10,002, even after deletes.

## Representation

One article, exactly (keys in this order, no whitespace):

```
{"id":7,"title":"...","body":"..."|null,"author_id":11,"published":true|false,"created_at":"2024-01-01 00:07:07","updated_at":"2024-01-01 01:07:07","author":{"id":11,"name":"R&D Bot"}}
```

This is Rails' / Facet's `as_json` with `include: { author: { only: [:id, :name] } }`:
the columns in table order, then the author. Every endpoint that returns an
article returns this shape.

**JSON strings**: `"` → `\"`, `\` → `\\`, control characters U+0000–U+001F
as `\n` `\r` `\t` `\b` `\f` or `\u00XX` (lowercase hex); nothing else is
escaped: no `\/`, no `<` for `<`/`>`/`&`, non-ASCII stays raw UTF-8
(the same rules as bench/page/SPEC.md). Integers are plain decimals;
`published` is `true`/`false`; a NULL body is `null`.

## Endpoints

| Request | Success | Failure |
|---|---|---|
| `GET /articles?page=N` | 200, JSON array of the page | |
| `GET /articles/:id` | 200, the article | 404 |
| `POST /articles` | 201, the created article | 422 errors |
| `PATCH /articles/:id` | 200, the updated article | 404; 422 errors |
| `DELETE /articles/:id` | 204, empty body | 404 |
| any other path, or a non-numeric `:id` | | 404 |

Responses with a body carry `Server`, `Date`, `Content-Type`
(`application/json` with or without `; charset=utf-8` for 200/201/422) and
`Content-Length` (no chunked encoding). A 204 has no body (a
`Content-Length: 0` is allowed, not required). The body of a 404 is not
checked. HTTP/1.1 keep-alive is required: the validation sends its whole
script over one connection, including after 204, 404 and 422 responses.
`PUT /articles/:id` may behave like PATCH (Rails routes both); it is not
used.

### Index

`GET /articles` (page 1) or `GET /articles?page=N`: 20 articles per page,
newest id first: `ORDER BY id DESC LIMIT 20 OFFSET (N-1)*20`, each with its
author. `N` is a decimal integer; missing, non-numeric or < 1 means page 1
(only valid values are tested). A page past the end is `[]`. Other query
parameters are ignored.

### Create and update

The request body is JSON (`Content-Type: application/json`), wrapped in the
resource name, as Rails' `params.require(:article).permit(:title, :body, :author_id, :published)`
expects:

```
{"article":{"title":"Hello","body":"Text","author_id":3,"published":true}}
```

`title` and `body` are strings, `author_id` an integer (or `null`),
`published` a boolean. Strings may use any JSON escape, including
`\uXXXX` surrogate pairs. A `body` of `""` is stored as `""` (not NULL).
(`"body": null` is not sent: Rails would store NULL, but Facet's params are
strings, as form params are, and a JSON `null` arrives as `""`.) Keys other than these four are ignored. The
harness always sends valid JSON with the `article` wrapper (anything else
is unspecified; Rails answers 400).

* **Create**: missing keys take the column default (`body` NULL,
  `published` false). `created_at` = `updated_at` = now.
* **Update**: only the keys present change; the others keep their stored
  values. `updated_at` = now; `created_at` does not change. (Every update
  the harness sends changes at least one attribute; an update that changes
  nothing is unspecified.)

**Validation** runs on the resulting record (as Active Record does, after
the attributes are assigned), and produces, in this key order, only the
attributes that fail:

| key | condition | message |
|---|---|---|
| `author` | `author_id` is null/missing, or no author has that id | `must exist` |
| `title` | null/missing, or empty, or only ASCII whitespace | `can't be blank` |
| `title` | otherwise, more than 200 **characters** (Unicode code points, not bytes or UTF-16 units) | `is too long (maximum is 200 characters)` |

A record that fails is not written, and the response is 422 with exactly

```
{"errors":{"author":["must exist"],"title":["can't be blank"]}}
```

(both keys only when both fail; one message per key). This is Rails' and
Facet's message text and `{ errors: record.errors.to_h }`.

### Timestamps

Servers set timestamps from their own clock, in UTC, truncated to the
second, formatted `YYYY-MM-DD HH:MM:SS`. Since they cannot be predicted,
the validator matches every timestamp the server sets against that format
and accepts it if it lies within 2 seconds of the window in which the
request was in flight; on create, `created_at` must equal `updated_at`.
After that the value is part of the record: later responses must repeat it
exactly. Seeded timestamps must come back byte for byte.

## Queries

What each request does is up to the implementation (an ORM is expected to
issue its usual queries: a page of articles plus their authors with
`includes(:author)`, or a join; an existence check of the author before
an insert; a re-read after a write, or not), as long as the responses are
right and every write is in the database before its response is sent.
Nothing may be cached across requests except prepared statements.

## The validation script

`bench/crud_run.rb` holds an executable reference model of this document:
it loads the seed into memory, and for each scripted request computes the
expected status and body, sends the request, and compares. The script
(all on one keep-alive connection, then 4 GETs pipelined) covers: pages 1,
2, 500 (the last full page, ids 20..1) and 501 (`[]`); show of seeded
articles with escapes, a NULL body and an author whose name needs escaping;
404 for a missing and a non-numeric id; creates (escapes in the body,
`é`/`🔥` escapes in the request, missing optional keys, a
200-character title made of 2- and 4-byte characters, which is valid);
422s (empty title, whitespace title, missing title with a missing author,
missing author, a 201-character title); updates (partial, a null author, an
invalid author, a blank title, a new body and author, a missing id); delete, then 404 for show and delete of the same id; a create after
the delete (id not reused); index pages reflecting all of it.

## The load (`bench/crudload`)

`bench/crudload` (Go) opens `-c` keep-alive connections (default 64), one
request in flight on each, and picks each request from a fixed mix with a
per-connection deterministic random sequence:

| share | request | expected |
|---|---|---|
| 60% | `GET /articles?page=N`, N uniform in 1..10 | 200 |
| 25% | `GET /articles/:id`, id uniform in 1..10,000 | 200 |
| 10% | `POST /articles`, valid, ~250-byte JSON body, random author | 201 |
| 4% | `PATCH /articles/:id`, id uniform in 1..10,000, new title (and sometimes `published`) | 200 |
| 1% | `DELETE /articles/:id` of an article this connection created (if it has none yet: a create) | 204 |

Seeded articles are never deleted, so shows and updates never miss. Any
other status, or a malformed response, counts as an error. It reports
requests/s, p50/p99 latency (overall and for writes) and how many articles
it created and deleted; after the run the harness checks the article count
in the database against those numbers (lost or phantom writes).

## Checking an implementation

```sh
ruby bench/crud/seed.rb                      # once (bench/build.sh crud-db does it)
ruby bench/crud_run.rb -validate-only -only Go
VERBOSE=1 ruby bench/crud_run.rb -validate-only -only Go   # with the server's stderr
```

A mismatch prints the step, the request, and the first differing offset
with context.
