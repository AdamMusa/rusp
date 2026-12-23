defmodule Page.User do
  use Ecto.Schema

  schema "users" do
    field(:name, :string)
    timestamps(inserted_at: :created_at, type: :naive_datetime)
  end
end
