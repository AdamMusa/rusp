import Config

# Production: no code reloading, no per-request logging, no query logging.
config :crud, CrudWeb.Endpoint, server: true, code_reloader: false, check_origin: false
config :crud, Crud.Repo, log: false
config :phoenix, :logger, false
config :logger, level: :warning
