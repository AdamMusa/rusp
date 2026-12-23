defmodule CrudWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :crud

  plug(:server_header)

  plug(Plug.Parsers,
    parsers: [:json],
    pass: ["application/json"],
    json_decoder: Phoenix.json_library()
  )

  plug(CrudWeb.Router)

  defp server_header(conn, _opts), do: Plug.Conn.put_resp_header(conn, "server", "Phoenix")
end
