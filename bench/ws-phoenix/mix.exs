# The Action Cable JSON workload of bench/ws_run.rb in Phoenix on Bandit.
# Phoenix Channels speak their own wire protocol, so the Action Cable
# protocol is a raw WebSocket handler (the WebSock behaviour, upgraded from
# a Phoenix controller) and broadcasts go through Phoenix.PubSub, as a
# Phoenix app broadcasts. Built as a release with MIX_ENV=prod
# (bench/build.sh phoenix); the harness runs _build/prod/rel/cable/bin/cable start.
defmodule Cable.MixProject do
  use Mix.Project

  def project do
    [
      app: :cable,
      version: "0.1.0",
      elixir: "~> 1.15",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      releases: [cable: [include_executables_for: [:unix]]]
    ]
  end

  def application do
    [mod: {Cable.Application, []}, extra_applications: [:logger]]
  end

  defp deps do
    [
      {:phoenix, "~> 1.8.0"},
      {:phoenix_pubsub, "~> 2.1"},
      {:bandit, "~> 1.16"},
      {:websock_adapter, "~> 0.5"},
      {:jason, "~> 1.4"}
    ]
  end
end
