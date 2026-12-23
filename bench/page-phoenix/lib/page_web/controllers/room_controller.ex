defmodule PageWeb.RoomController do
  use PageWeb, :controller
  alias Page.Chat

  plug(:load_room)

  # GET /rooms/:id -- room_html/show.html.heex
  def show(conn, _params) do
    room = conn.assigns.room

    conn
    |> put_view(PageWeb.RoomHTML)
    |> render(:show, room: room, messages: Chat.latest_messages(room))
  end

  # GET /rooms/:id/messages.json
  def messages(conn, _params) do
    conn
    |> put_view(PageWeb.RoomJSON)
    |> render(:messages, messages: Chat.latest_messages(conn.assigns.room))
  end

  defp load_room(conn, _opts) do
    with {id, ""} <- Integer.parse(conn.params["id"]),
         %Page.Room{} = room <- Chat.get_room(id) do
      assign(conn, :room, room)
    else
      _ -> conn |> send_resp(404, "Not Found") |> halt()
    end
  end
end
