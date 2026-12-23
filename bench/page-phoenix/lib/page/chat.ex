defmodule Page.Chat do
  @moduledoc "The room and its newest messages (two queries: messages, then their users)."
  import Ecto.Query
  alias Page.{Repo, Room, Message}

  def get_room(id), do: Repo.get(Room, id)

  def latest_messages(%Room{id: id}, n \\ 40) do
    from(m in Message,
      where: m.room_id == ^id,
      order_by: [desc: m.created_at, desc: m.id],
      limit: ^n,
      preload: [:user]
    )
    |> Repo.all()
  end
end
