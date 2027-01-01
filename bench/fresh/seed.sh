#!/bin/sh
# Seeds a database for bench/fresh: DB=path/to/file.sqlite3 bench/fresh/seed.sh
# The items table is created by the Rusp app's migration when the file comes
# from the harness (it starts the Rusp binary once on an empty file); on an
# empty file this creates the same schema. Then 1,000 rows: id i, name
# "item i", qty i.
set -e
: "${DB:?DB=path}"
sqlite3 "$DB" <<'SQL'
PRAGMA journal_mode = WAL;
CREATE TABLE IF NOT EXISTS "items" ("id" integer PRIMARY KEY AUTOINCREMENT NOT NULL, "name" varchar, "qty" integer, "created_at" datetime(6) NOT NULL, "updated_at" datetime(6) NOT NULL);
DELETE FROM items;
WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 1000)
INSERT INTO items (id, name, qty, created_at, updated_at)
  SELECT i, 'item ' || i, i, '2027-01-01 00:00:00.000000', '2027-01-01 00:00:00.000000' FROM n;
PRAGMA wal_checkpoint(TRUNCATE);
SQL
