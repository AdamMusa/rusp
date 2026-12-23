import Config

config :crud, ecto_repos: [Crud.Repo]

config :crud, CrudWeb.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  render_errors: [formats: [json: CrudWeb.ErrorJSON], layout: false],
  secret_key_base: String.duplicate("facet-bench-not-a-secret-", 3)

config :phoenix, :json_library, Jason

import_config "#{config_env()}.exs"
