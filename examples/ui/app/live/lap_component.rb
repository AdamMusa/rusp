# A live component inside ClockLive: its own state (the laps) and its own
# events (rusp-target="<%= myself %>"); the clock's ticks arrive through
# update on every render of the clock.
class LapComponent < Rusp::LiveComponent
  def mount(params)
    @laps = [0].first(0)
    @ticks = 0
  end

  def update_assigns(assigns)
    @ticks = assigns[:ticks].to_i
  end

  def lap
    @laps << @ticks
  end
end
