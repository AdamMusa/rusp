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

  # Changes nothing: the cost of an event's round trip without a render
  # (bench/live_run.rb's "noop" cell).
  def noop; end
end
