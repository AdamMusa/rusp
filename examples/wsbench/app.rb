# WebSocket benchmark app: the same behaviour as bench/ws-{go,rust,bun,node}.
# Compiled directly with spinel (no `facet build`), so it spells out what
# the build would generate: the channel registry and the action dispatch.
require_relative "../../lib/facet"

class BenchChannel < Facet::Channel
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

  def facet_perform_action(action, data)
    case action
    when "echo" then echo(data)
    when "broadcast" then broadcast(data)
    else super(action, data)
    end
  end
end

Facet.channels do |name|
  case name
  when "BenchChannel" then BenchChannel.new
  end
end

Facet.routes do
  cable "/cable"
end

Facet.run
