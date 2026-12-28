# A streamed body: n lines, a pause between each, each naming the worker
# that wrote it (the shared-connections test stops that worker mid-stream).
class TicksController < ApplicationController
  include ActionController::Live
  skip_forgery_protection

  def show
    n = (params[:n] || "5").to_s.to_i
    pause = (params[:ms] || "100").to_s.to_i / 1000.0
    response.headers["Content-Type"] = "text/plain; charset=utf-8"
    pid = Rusp::Native.rusp_getpid.to_s
    n.times do |i|
      response.stream.write("#{pid} #{i}\n")
      sleep pause
    end
  ensure
    response.stream.close
  end
end
