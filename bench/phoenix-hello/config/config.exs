import Config

config :hello, HelloWeb.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  render_errors: [formats: [json: HelloWeb.ErrorJSON], layout: false],
  secret_key_base: String.duplicate("facet-bench-not-a-secret-", 3)

config :phoenix, :json_library, Jason

import_config "#{config_env()}.exs"
