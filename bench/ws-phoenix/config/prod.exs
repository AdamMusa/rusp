import Config

config :cable, CableWeb.Endpoint, server: true, code_reloader: false, check_origin: false
config :phoenix, :logger, false
config :logger, level: :warning
