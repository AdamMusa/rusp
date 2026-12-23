defmodule Crud.Application do
  use Application

  @impl true
  def start(_type, _args) do
    Supervisor.start_link([Crud.Repo, CrudWeb.Endpoint],
      strategy: :one_for_one,
      name: Crud.Supervisor
    )
  end
end
