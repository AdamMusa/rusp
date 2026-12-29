# A Rusp.spawn block that sleeps in a loop, with no request in flight:
# GET /start starts it (once), GET /count answers how many times it woke.
# (test/coroutine_feature_test.rb: the loop's own pass runs coroutine
# timers, not only while requests are parked)
require_relative "../../../lib/rusp"

$ticks = 0
$started = false

class TickController < Rusp::Controller
  def start
    unless $started
      $started = true
      Rusp.spawn do
        while $ticks < 1_000_000
          Rusp.sleep_ms(50)
          $ticks += 1
        end
      end
    end
    render plain: "started"
  end

  def count
    render plain: $ticks.to_s
  end
end

Rusp.routes do
  get "/start", to: "tick#start"
  get "/count", to: "tick#count"
end

Rusp.run
