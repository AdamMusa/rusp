# Vendored SQLite

The official SQLite 3.53.4 amalgamation (`sqlite3.c`, `sqlite3.h`), public
domain, unmodified (source: `https://www.sqlite.org/2026/sqlite-amalgamation-3530400.zip`;
SHA-256 of `sqlite3.c` as vendored here: `b1dd5d74ec7f29055a6684fa06fb3c2f6821c87dd38f9a458dfd2e8a1db28189`).

`build.sh` compiles it once into `build/sqlite/libfacet_sqlite3.a` with the
flags Facet wants (single-threaded, FTS5, no memory statistics, ...), and
`facet build` links that archive into every database app. The Ruby side is
`lib/facet/sqlite.rb`. Do not edit the amalgamation; replace both files to
upgrade.
