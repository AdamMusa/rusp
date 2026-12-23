defmodule HelloWeb.HelloController do
  use HelloWeb, :controller

  def index(conn, _params), do: text(conn, "Hello, World!")

  # Serialized per request by Jason.
  def message(conn, _params), do: json(conn, %{message: "Hello, World!"})

  def user(conn, %{"id" => id}), do: json(conn, %{id: id, name: "User " <> id})
end
