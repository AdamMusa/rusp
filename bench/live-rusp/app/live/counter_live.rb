class CounterLive < Rusp::Live
  def mount(params)
    @count = 0
  end

  def inc
    @count += 1
  end

  def dec
    @count -= 1
  end
end
