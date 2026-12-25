# Server-sent events from broadcasts: GET /events?stream=news
class EventsController < ApplicationController
  include ActionController::Live

  def index
    sse = Facet::SSE.new(response.stream)
    sse.comment("ready")
    sse.each_message(params[:stream].to_s, heartbeat: 15) do |payload|
      sse.write(payload, event: "message")
    end
  ensure
    sse&.close
  end
end
