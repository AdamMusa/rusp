defmodule PageWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :page

  plug(:server_header)
  plug(PageWeb.Router)

  defp server_header(conn, _opts), do: Plug.Conn.put_resp_header(conn, "server", "Phoenix")
end
