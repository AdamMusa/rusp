import Config

# Production: no code reloading, no per-request logging.
config :hello, HelloWeb.Endpoint, server: true, code_reloader: false, check_origin: false
config :phoenix, :logger, false
config :logger, level: :warning
