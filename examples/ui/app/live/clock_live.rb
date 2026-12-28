# A second live page: live navigation from /live/products mounts it over
# the same WebSocket. A temporary assign (the log is sent, not kept), JS
# commands and a client hook.
class ClockLive < Rusp::Live
  every 1000, :tick
  temporary_assign :log, [""].first(0)

  def mount(params)
    @ticks = 0
    @log = [""].first(0)
    self.page_title = "Clock"
  end

  def tick
    @ticks += 1
    @log = ["tick #{@ticks}"]
  end

  def boom
    raise ArgumentError, "the boom button"
  end
end
