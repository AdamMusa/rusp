class CounterLive < Facet::Live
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

  def handle_event(name, params)
    if name == "reset"
      @count = 0
      push_event("reset", { "count" => 0 })
    end
  end

  # Facet::Live.broadcast("counter", { "by" => "100" }) from PagesController#bump
  def handle_info(message)
    @count += message[:by].to_i
  end
end
