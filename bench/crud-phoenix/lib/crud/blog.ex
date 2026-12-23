defmodule Crud.Blog do
  @moduledoc "The Blog context: articles and their authors."
  import Ecto.Query
  alias Crud.Repo
  alias Crud.Blog.{Article, Author}

  @per_page 20

  @doc "A page of articles, newest id first, with their authors (two queries)."
  def list_articles(page) do
    from(a in Article,
      order_by: [desc: a.id],
      limit: @per_page,
      offset: ^((page - 1) * @per_page),
      preload: [:author]
    )
    |> Repo.all()
  end

  def get_article(id) do
    case Repo.get(Article, id) do
      nil -> {:error, :not_found}
      article -> {:ok, Repo.preload(article, :author)}
    end
  end

  def author_exists?(id), do: Repo.exists?(from(a in Author, where: a.id == ^id))

  def create_article(attrs) do
    with {:ok, article} <- %Article{} |> Article.changeset(attrs) |> Repo.insert() do
      {:ok, Repo.preload(article, :author)}
    end
  end

  def update_article(%Article{} = article, attrs) do
    with {:ok, article} <- article |> Article.changeset(attrs) |> Repo.update() do
      {:ok, Repo.preload(article, :author, force: true)}
    end
  end

  def delete_article(%Article{} = article), do: Repo.delete(article)
end
