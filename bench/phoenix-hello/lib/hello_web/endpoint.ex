defmodule HelloWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :hello

  # Every bench server sends Server, Date (Bandit adds it), Content-Type
  # and Content-Length.
  plug(:server_header)
  plug(HelloWeb.Router)

  defp server_header(conn, _opts), do: Plug.Conn.put_resp_header(conn, "server", "Phoenix")
end
