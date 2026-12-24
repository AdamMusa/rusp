defmodule CableWeb.CableSocket do
  @moduledoc """
  The Action Cable JSON protocol over a raw WebSocket (one process per
  socket): welcome on connect; `subscribe` to BenchChannel -> confirm (any
  other channel -> reject); `message` for a subscribed identifier whose data
  has `"action":"echo"` -> reply to the sender, `"action":"broadcast"` ->
  every subscriber. The envelope and the inner data are parsed and
  `{"identifier":...,"message":<data>}` is re-serialized, as an Action Cable
  app does. Broadcasts go through Phoenix.PubSub: the frame is encoded once
  and the same binary is sent to every subscribed socket process.
  """
  @behaviour WebSock

  # One PubSub topic per subscription identifier: one for bench/ws_run.rb,
  # one per room for bench/scale_run.rb.
  @impl true
  def init(_), do: {:push, {:text, ~s({"type":"welcome"})}, %{subscribed: %{}}}

  @impl true
  def handle_in({raw, opcode: :text}, state) do
    case Jason.decode(raw) do
      {:ok, %{"command" => "subscribe", "identifier" => id}} ->
        case Jason.decode(id) do
          {:ok, %{"channel" => "BenchChannel"}} ->
            if not Map.has_key?(state.subscribed, id),
              do: :ok = Phoenix.PubSub.subscribe(Cable.PubSub, id)

            state = %{state | subscribed: Map.put(state.subscribed, id, true)}

            {:push, {:text, Jason.encode!(%{identifier: id, type: "confirm_subscription"})},
             state}

          _ ->
            {:push, {:text, Jason.encode!(%{identifier: id, type: "reject_subscription"})}, state}
        end

      {:ok, %{"command" => "message", "identifier" => id, "data" => data}} ->
        with true <- Map.has_key?(state.subscribed, id),
             {:ok, %{"action" => action} = data} <- Jason.decode(data) do
          out = Jason.encode!(%{identifier: id, message: data})

          case action do
            "echo" ->
              {:push, {:text, out}, state}

            "broadcast" ->
              Phoenix.PubSub.broadcast(Cable.PubSub, id, {:cable, out})
              {:ok, state}

            _ ->
              {:ok, state}
          end
        else
          _ -> {:ok, state}
        end

      _ ->
        {:ok, state}
    end
  end

  def handle_in(_frame, state), do: {:ok, state}

  @impl true
  def handle_info({:cable, out}, state), do: {:push, {:text, out}, state}
  def handle_info(_msg, state), do: {:ok, state}

  @impl true
  def terminate(_reason, _state), do: :ok
end
