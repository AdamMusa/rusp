defmodule PageWeb.RoomHTML do
  use PageWeb, :html

  embed_templates("room_html/*")

  def hm(at), do: Calendar.strftime(at, "%H:%M")
end
