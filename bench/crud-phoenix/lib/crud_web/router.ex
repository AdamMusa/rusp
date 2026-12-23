defmodule CrudWeb.Router do
  use CrudWeb, :router

  pipeline :api do
    plug(:accepts, ["json"])
  end

  scope "/", CrudWeb do
    pipe_through(:api)
    resources("/articles", ArticleController, only: [:index, :show, :create, :update, :delete])
  end
end
