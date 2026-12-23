# The CRUD API (bench/crud/SPEC.md) in Phoenix: Bandit, Ecto with
# ecto_sqlite3, a context module, changesets, JSON views and a fallback
# controller, as `mix phx.gen.json` lays them out. Built as a release with
# MIX_ENV=prod (bench/build.sh phoenix); the harness runs
# _build/prod/rel/crud/bin/crud start.
defmodule Crud.MixProject do
  use Mix.Project

  def project do
    [
      app: :crud,
      version: "0.1.0",
      elixir: "~> 1.15",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      releases: [crud: [include_executables_for: [:unix]]]
    ]
  end

  def application do
    [mod: {Crud.Application, []}, extra_applications: [:logger]]
  end

  defp deps do
    [
      {:phoenix, "~> 1.8.0"},
      {:bandit, "~> 1.16"},
      {:jason, "~> 1.4"},
      {:ecto_sql, "~> 3.13"},
      {:ecto_sqlite3, "~> 0.22"}
    ]
  end
end
