import Config

config :cable, CableWeb.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  pubsub_server: Cable.PubSub,
  render_errors: [formats: [json: CableWeb.ErrorJSON], layout: false],
  secret_key_base: String.duplicate("facet-bench-not-a-secret-", 3)

config :phoenix, :json_library, Jason

import_config "#{config_env()}.exs"
