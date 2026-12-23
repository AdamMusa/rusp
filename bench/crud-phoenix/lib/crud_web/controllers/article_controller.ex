defmodule CrudWeb.ArticleController do
  use CrudWeb, :controller
  alias Crud.Blog

  action_fallback(CrudWeb.FallbackController)

  # GET /articles?page=N
  def index(conn, params) do
    render(conn, :index, articles: Blog.list_articles(page(params["page"])))
  end

  # GET /articles/:id
  def show(conn, %{"id" => id}) do
    with {:ok, article} <- fetch(id) do
      render(conn, :show, article: article)
    end
  end

  # POST /articles
  def create(conn, %{"article" => article_params}) do
    with {:ok, article} <- Blog.create_article(article_params) do
      conn
      |> put_status(:created)
      |> render(:show, article: article)
    end
  end

  # PATCH/PUT /articles/:id
  def update(conn, %{"id" => id, "article" => article_params}) do
    with {:ok, article} <- fetch(id),
         {:ok, article} <- Blog.update_article(article, article_params) do
      render(conn, :show, article: article)
    end
  end

  # DELETE /articles/:id
  def delete(conn, %{"id" => id}) do
    with {:ok, article} <- fetch(id),
         {:ok, _} <- Blog.delete_article(article) do
      send_resp(conn, :no_content, "")
    end
  end

  # A non-numeric id is a 404, as Rails' find raises RecordNotFound.
  defp fetch(id) do
    case Integer.parse(id) do
      {id, ""} -> Blog.get_article(id)
      _ -> {:error, :not_found}
    end
  end

  defp page(nil), do: 1

  defp page(p) do
    case Integer.parse(p) do
      {n, _} when n >= 1 -> n
      _ -> 1
    end
  end
end
