defmodule CrudWeb.ArticleJSON do
  alias Crud.Blog.Article

  def index(%{articles: articles}), do: for(a <- articles, do: data(a))

  def show(%{article: article}), do: data(article)

  # Rails' as_json order (the columns, then the author): Jason.OrderedObject
  # keeps it (a map's keys would come out sorted).
  defp data(%Article{} = a) do
    Jason.OrderedObject.new(
      id: a.id,
      title: a.title,
      body: a.body,
      author_id: a.author_id,
      published: a.published,
      created_at: NaiveDateTime.to_string(a.created_at),
      updated_at: NaiveDateTime.to_string(a.updated_at),
      author: Jason.OrderedObject.new(id: a.author.id, name: a.author.name)
    )
  end
end
