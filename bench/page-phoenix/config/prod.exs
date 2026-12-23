import Config

# Production: no code reloading, no per-request logging, no query logging.
config :page, PageWeb.Endpoint, server: true, code_reloader: false, check_origin: false
config :page, Page.Repo, log: false
config :phoenix, :logger, false
config :logger, level: :warning
