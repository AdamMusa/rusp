defmodule Cable.Application do
  use Application

  @impl true
  def start(_type, _args) do
    children = [
      # Phoenix.PubSub's local registry is partitioned one per scheduler,
      # so subscribers and broadcasts spread over all cores.
      {Phoenix.PubSub, name: Cable.PubSub},
      CableWeb.Endpoint
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: Cable.Supervisor)
  end
end
