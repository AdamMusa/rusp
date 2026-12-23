# The room page (bench/page/SPEC.md) in Phoenix: Bandit, Ecto with
# ecto_sqlite3, a HEEx template for the HTML, Jason for the JSON. Built as a
# release with MIX_ENV=prod (bench/build.sh phoenix); the harness runs
# _build/prod/rel/page/bin/page start.
defmodule Page.MixProject do
  use Mix.Project

  def project do
    [
      app: :page,
      version: "0.1.0",
      elixir: "~> 1.15",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      releases: [page: [include_executables_for: [:unix]]]
    ]
  end

  def application do
    [mod: {Page.Application, []}, extra_applications: [:logger]]
  end

  defp deps do
    [
      {:phoenix, "~> 1.8.0"},
      {:phoenix_html, "~> 4.2"},
      {:phoenix_live_view, "~> 1.1"},
      {:bandit, "~> 1.16"},
      {:jason, "~> 1.4"},
      {:ecto_sql, "~> 3.13"},
      {:ecto_sqlite3, "~> 0.22"}
    ]
  end
end
