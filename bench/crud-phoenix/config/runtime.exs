import Config

config :crud, CrudWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: String.to_integer(System.get_env("PORT") || "8705")]

# SQLite in WAL mode, synchronous=NORMAL, foreign keys on, 5 s busy timeout
# (bench/crud/SPEC.md). Timestamps are stored as "YYYY-MM-DD HH:MM:SS" text
# (Rails' and Facet's format). The pool has 2 connections per scheduler, as
# the Go server's database/sql pool has 2 per GOMAXPROCS; Exqlite runs each
# query on a dirty scheduler and SQLite serializes the writers.
config :crud, Crud.Repo,
  database: System.get_env("CRUD_DB") || Path.expand("../crud/crud.sqlite3", File.cwd!()),
  journal_mode: :wal,
  synchronous: :normal,
  foreign_keys: :on,
  busy_timeout: 5000,
  datetime_type: :text_datetime,
  pool_size: 2 * System.schedulers_online()
