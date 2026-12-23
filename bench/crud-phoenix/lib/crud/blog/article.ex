defmodule Crud.Blog.Article do
  use Ecto.Schema
  import Ecto.Changeset

  schema "articles" do
    field(:title, :string)
    field(:body, :string)
    field(:published, :boolean, default: false)
    belongs_to(:author, Crud.Blog.Author)
    timestamps(inserted_at: :created_at, type: :naive_datetime)
  end

  @doc """
  Casts and validates the permitted attributes, with Rails' messages (the
  spec's): title present and at most 200 characters, author must exist.
  """
  def changeset(article, attrs) do
    article
    |> cast(attrs, [:title, :body, :author_id, :published])
    |> keep_empty_body(attrs)
    |> validate_author()
    |> validate_required(:title, message: "can't be blank")
    |> validate_length(:title,
      max: 200,
      count: :codepoints,
      message: "is too long (maximum is 200 characters)"
    )
  end

  # cast/3 turns "" (and blank strings) into nil, which is what makes a blank
  # title fail validate_required; Rails keeps an empty body as "", so put it back.
  defp keep_empty_body(changeset, %{"body" => ""}), do: put_change(changeset, :body, "")
  defp keep_empty_body(changeset, _attrs), do: changeset

  # belongs_to :author is required in Rails: the author must exist.
  defp validate_author(changeset) do
    case get_field(changeset, :author_id) do
      nil ->
        add_error(changeset, :author, "must exist")

      id ->
        if Crud.Blog.author_exists?(id),
          do: changeset,
          else: add_error(changeset, :author, "must exist")
    end
  end
end
