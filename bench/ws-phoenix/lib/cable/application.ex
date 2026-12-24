defmodule Cable.Application do
  use Application

  @impl true
  def start(_type, _args) do
    children = [
      # Phoenix.PubSub's local registry is partitioned one per scheduler,
      # so subscribers and broadcasts spread over all cores.
      {Phoenix.PubSub, name: Cable.PubSub},
      CableWeb.Endpoint
    ] ++ extra_listeners()

    Supervisor.start_link(children, strategy: :one_for_one, name: Cable.Supervisor)
  end

  # PORTS=a-b (bench/scale_run.rb): the endpoint listens on a (config/runtime.exs),
  # and one more Bandit listener serves the same endpoint on each further port.
  defp extra_listeners do
    case String.split(System.get_env("PORTS") || "", "-") do
      [lo, hi] ->
        for p <- (String.to_integer(lo) + 1)..String.to_integer(hi)//1 do
          Supervisor.child_spec(
            {Bandit, plug: CableWeb.Endpoint, ip: {127, 0, 0, 1}, port: p, scheme: :http},
            id: {:listener, p}
          )
        end

      _ ->
        []
    end
  end
end
