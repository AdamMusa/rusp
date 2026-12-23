defmodule Crud.Blog.Author do
  use Ecto.Schema

  schema "authors" do
    field(:name, :string)
    has_many(:articles, Crud.Blog.Article)
    timestamps(inserted_at: :created_at, type: :naive_datetime)
  end
end
