defmodule CableWeb.CableController do
  use CableWeb, :controller

  # GET /cable: upgrade to a WebSocket handled by CableWeb.CableSocket,
  # selecting the actioncable-v1-json subprotocol when the client offers it.
  def connect(conn, _params) do
    offered = conn |> get_req_header("sec-websocket-protocol") |> Enum.join(",")

    conn =
      if String.contains?(offered, "actioncable-v1-json"),
        do: put_resp_header(conn, "sec-websocket-protocol", "actioncable-v1-json"),
        else: conn

    conn
    |> WebSockAdapter.upgrade(CableWeb.CableSocket, %{}, timeout: :infinity, compress: false)
    |> halt()
  end
end
