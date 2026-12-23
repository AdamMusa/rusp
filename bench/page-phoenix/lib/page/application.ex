defmodule Page.Application do
  use Application

  @impl true
  def start(_type, _args) do
    Supervisor.start_link([Page.Repo, PageWeb.Endpoint],
      strategy: :one_for_one,
      name: Page.Supervisor
    )
  end
end
