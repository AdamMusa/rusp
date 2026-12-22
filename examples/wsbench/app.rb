# WebSocket benchmark app: the same behaviour as bench/ws-{go,rust,bun,node}.
require_relative "../../lib/facet"

class BenchChannel < Facet::Channel
  actions :echo, :broadcast

  def subscribed
    stream_from "bench"
  end

  # Reply to the sender only.
  def echo(data)
    transmit(data)
  end

  # Every subscriber, on every worker.
  def broadcast(data)
    Facet.broadcast("bench", data)
  end
end

Facet.routes do
  cable "/cable"
end

Facet.run
