defmodule HelloWeb.Router do
  use HelloWeb, :router

  scope "/", HelloWeb do
    get("/", HelloController, :index)
    get("/json", HelloController, :message)
    get("/users/:id", HelloController, :user)
  end
end
