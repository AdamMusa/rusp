# The bench/run.rb endpoints in Phoenix on Bandit (Phoenix 1.8's default
# adapter). Built as a release with MIX_ENV=prod (bench/build.sh phoenix);
# the harness runs _build/prod/rel/hello/bin/hello start.
defmodule Hello.MixProject do
  use Mix.Project

  def project do
    [
      app: :hello,
      version: "0.1.0",
      elixir: "~> 1.15",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      releases: [hello: [include_executables_for: [:unix]]]
    ]
  end

  def application do
    [mod: {Hello.Application, []}, extra_applications: [:logger]]
  end

  defp deps do
    [
      {:phoenix, "~> 1.8.0"},
      {:bandit, "~> 1.16"},
      {:jason, "~> 1.4"}
    ]
  end
end
