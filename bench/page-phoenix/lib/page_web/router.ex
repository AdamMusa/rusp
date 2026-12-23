defmodule PageWeb.Router do
  use PageWeb, :router

  pipeline :browser do
    plug(:accepts, ["html"])
  end

  pipeline :api do
    plug(:accepts, ["json"])
  end

  scope "/", PageWeb do
    pipe_through(:browser)
    get("/rooms/:id", RoomController, :show)
  end

  scope "/", PageWeb do
    pipe_through(:api)
    get("/rooms/:id/messages.json", RoomController, :messages)
  end
end
