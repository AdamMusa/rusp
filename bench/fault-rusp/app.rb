# The fault-tolerance and isolation benchmark app (bench/sup_run.rb): the
# endpoints every server in that comparison serves, written as ordinary
# controller code.
#   bin/rusp build bench/fault-rusp/app.rb -o build/fault-rusp
#   RUSP_PARK=1 PORT=13000 build/fault-rusp
require_relative "../../lib/rusp"

class ApplicationController < Rusp::Controller
end

class FaultController < ApplicationController
  def ok
    render plain: "ok"
  end

  # A handler that fails: the request answers 500, the worker carries on.
  def crash
    raise "boom"
  end

  # Waits without holding up the worker (the request parks on its
  # coroutine; RUSP_PARK=1).
  def sleep_ms
    Rusp.sleep_ms(params[:ms].to_i)
    render plain: "ok"
  end

  # A CPU hog: spins for ms of wall time.
  def cpu
    ms = params[:ms].to_i
    t0 = Rusp::Co.rusp_co_clock_ms
    x = 0
    x += 1 while Rusp::Co.rusp_co_clock_ms - t0 < ms
    render plain: x > 0 ? "ok" : "ok"
  end

  # A blocking call: the plain sleep, which holds the worker's loop.
  def block
    sleep(params[:ms].to_i / 1000.0)
    render plain: "ok"
  end

  # A recursion that never ends: SystemStackError in this request only
  # (500), the worker carries on.
  def deep
    render plain: depth(0).to_s
  end

  # The worker that served it.
  def pid
    render plain: Rusp::Native.rusp_getpid.to_s
  end

  # The coroutine engine's counters (switches, parked, ...).
  def costats
    render plain: Rusp::Co.stats.map { |k, v| "#{k}=#{v}" }.join(" ")
  end

  private

  def depth(n)
    a = [n, n + 1]
    depth(n + 1) + a[0]
  end
end

Rusp.routes do
  root "fault#ok"
  get "/crash", to: "fault#crash"
  get "/sleep", to: "fault#sleep_ms"
  get "/cpu", to: "fault#cpu"
  get "/block", to: "fault#block"
  get "/pid", to: "fault#pid"
  get "/deep", to: "fault#deep"
  get "/costats", to: "fault#costats"
end

Rusp.run
