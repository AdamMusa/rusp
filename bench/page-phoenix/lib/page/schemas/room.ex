defmodule Page.Room do
  use Ecto.Schema

  schema "rooms" do
    field(:name, :string)
    has_many(:messages, Page.Message)
    timestamps(inserted_at: :created_at, type: :naive_datetime)
  end
end
