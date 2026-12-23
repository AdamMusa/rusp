defmodule Page.Message do
  use Ecto.Schema

  schema "messages" do
    field(:body, :string)
    belongs_to(:room, Page.Room)
    belongs_to(:user, Page.User)
    timestamps(inserted_at: :created_at, type: :naive_datetime)
  end
end
