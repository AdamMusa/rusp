defmodule CableWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :cable

  plug(:server_header)
  plug(CableWeb.Router)

  defp server_header(conn, _opts), do: Plug.Conn.put_resp_header(conn, "server", "Phoenix")
end
