import Config

config :page, PageWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: String.to_integer(System.get_env("PORT") || "8606")]

# Read-only (the page server never writes). Exqlite runs each query on a
# dirty scheduler; the pool has 2 connections per scheduler, as page-go's
# database/sql pool has 2 per GOMAXPROCS.
config :page, Page.Repo,
  database: System.get_env("PAGE_DB") || Path.expand("../page/campfire.sqlite3", File.cwd!()),
  mode: :readonly,
  journal_mode: :wal,
  pool_size: 2 * System.schedulers_online()
