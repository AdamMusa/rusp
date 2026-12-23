defmodule CableWeb.Router do
  use CableWeb, :router

  scope "/", CableWeb do
    get("/cable", CableController, :connect)
  end
end
