# Streaming actions (ActionController::Live on the event loop's fibers).
class StreamsController < ApplicationController
  include ActionController::Live

  # Server-sent events, a pause between each: the loop serves other
  # requests while this one sleeps.
  def ticker
    n = (params[:n] || 3).to_i
    pause = (params[:pause] || "0.2").to_f
    sse = Rusp::SSE.new(response.stream, event: "tick", retry: 1500)
    n.times do |i|
      sse.write({ "n" => i })
      sleep pause
    end
    sse.write("done", event: "end")
  ensure
    sse&.close
  end

  # Plain chunks; the status and a header are set before the first write.
  def chunks
    response.status = 201
    response.headers["Content-Type"] = "text/plain; charset=utf-8"
    response.headers["X-Stream"] = "yes"
    response.stream.write("alpha\n")
    response.stream.write("beta\n")
    response.stream << "gamma\n"
    response.stream.close
  end

  # More than the high-water mark many times over: written only as fast as
  # the client reads.
  def big
    piece = "x" * 65_535 + "\n"
    32.times { response.stream.write(piece) }
  end

  # Broadcasts to "files:feed" as events, until the client leaves.
  def feed
    sse = Rusp::SSE.new(response.stream)
    sse.comment("subscribed")
    sse.each_message("files:feed", heartbeat: 1) do |payload|
      sse.write(payload, event: "announce")
    end
  end

  def announce
    Rusp.broadcast("files:feed", { "msg" => params[:msg].to_s })
    render plain: "sent"
  end

  # Runs until the client disconnects; the ensure block records that it ran.
  def forever
    i = 0
    while true
      response.stream.write("tick #{i}\n")
      i += 1
      sleep 0.05
    end
  ensure
    File.open(File.join(ENV["TMPDIR"] || "/tmp", "live_ensure.log"), "a") { |f| f.write("closed #{params[:tag]}\n") }
  end

  # send_stream: a download written in chunks.
  def export
    send_stream(filename: "export.csv") do |stream|
      stream.write("id,name\n")
      3.times { |i| stream.write("#{i + 1},row #{i + 1}\n") }
    end
  end

  # A Live controller's action that does not stream: an ordinary response.
  def normal
    render plain: "not streamed"
  end

  def boom
    raise "failed before streaming"
  end
end
