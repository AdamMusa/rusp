# WebSocket benchmark app: the same behaviour as bench/ws-{go,rust,bun,node}.
# Compiled directly with spinel (no `rusp build`), so it spells out what
# the build would generate: the channel registry and the action dispatch.
require_relative "../../lib/rusp"

class BenchChannel < Rusp::Channel
  # One stream per identifier, as every rival server keys its topics:
  # bench/ws_run.rb subscribes everyone with {"channel":"BenchChannel"}
  # (one stream); bench/scale_run.rb adds "room":"r<N>" for many channels.
  def subscribed
    stream_from identifier
  end

  # Reply to the sender only.
  def echo(data)
    transmit(data)
  end

  # Every subscriber, on every worker.
  def broadcast(data)
    Rusp.broadcast(identifier, data)
  end

  # (`rusp build` generates this for a channel class whose code writes no
  # instance variable.)
  def rusp_stateless?
    true
  end

  # Both actions read `data` only to hand it whole to transmit or
  # Rusp.broadcast, so (as `rusp build` generates for such actions) they
  # run on the message's bytes, with no Hash; a message the scanner does
  # not take gets its parsed Hash wrapped the same way.
  def rusp_perform_view(action, data)
    case action
    when "echo" then echo(data)
    when "broadcast" then broadcast(data)
    else return false
    end
    true
  end

  def rusp_perform_action(action, data)
    case action
    when "echo" then echo(Rusp::CableData.wrap(data))
    when "broadcast" then broadcast(Rusp::CableData.wrap(data))
    else super(action, data)
    end
  end
end

Rusp.channels do |name|
  case name
  when "BenchChannel" then BenchChannel.new
  end
end

Rusp.routes do
  cable "/cable"
end

Rusp.run
