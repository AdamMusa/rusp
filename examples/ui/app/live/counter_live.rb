class CounterLive < Rusp::Live
  every 1000, :tick

  def mount(params)
    @count = (params[:start] || 0).to_i
    @ticks = 0
    subscribe("counter")
  end

  def inc(params)
    @count += (params[:by] || 1).to_i
  end

  def dec
    @count -= 1
  end

  def tick
    @ticks += 1
  end

  # Work handed to a coroutine; its result comes back through send_info
  # (handle_info below), and the diff is pushed.
  def later(params)
    me = self
    by = (params[:by] || "5").to_s
    Rusp.spawn { me.send_info({ "by" => by }) }
  end

  def handle_event(name, params)
    if name == "reset"
      @count = 0
      push_event("reset", { "count" => 0 })
    end
  end

  # Rusp::Live.broadcast("counter", { "by" => "100" }) from PagesController#bump,
  # and `later`'s send_info
  def handle_info(message)
    @count += message[:by].to_i
  end
end
