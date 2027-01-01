# A counter that every subscriber shares: `bump` broadcasts, and each
# view's handle_info adds to its own count (bench/live_run.rb's broadcast
# measurement).
class TickerLive < Rusp::Live
  def mount(params)
    @count = 0
    subscribe("ticker")
  end

  def bump
    Rusp::Live.broadcast("ticker", { "by" => "1" })
  end

  def handle_info(message)
    @count += message[:by].to_i
  end
end
