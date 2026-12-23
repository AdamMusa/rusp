import Config

config :page, ecto_repos: [Page.Repo]

config :page, PageWeb.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  render_errors: [formats: [html: PageWeb.ErrorHTML], layout: false],
  secret_key_base: String.duplicate("facet-bench-not-a-secret-", 3)

config :phoenix, :json_library, Jason

import_config "#{config_env()}.exs"
