# A Turbo Streams flow: the form posts with Turbo (Accept: turbo-stream),
# the new message reaches every open page through the model's broadcast
# over the WebSocket, and the response resets the form and the counter.
class MessagesController < ApplicationController
  def index
    @messages = Message.order(:id).to_a
  end

  def create
    @message = Message.new(params.require(:message).permit(:body))
    @message.room = "lobby"
    if @message.save
      if turbo_stream_request?
        render_turbo_stream turbo_stream.update("message_count", html: Message.count.to_s),
                            turbo_stream.replace("message_form", partial: "messages/form", locals: { message: Message.new })
      else
        redirect_to "/messages"
      end
    else
      render_turbo_stream turbo_stream.replace("message_form", partial: "messages/form", locals: { message: @message }),
                          status: 422
    end
  end

  # renders app/views/messages/destroy.turbo_stream.erb
  def destroy
    @message = Message.find(params[:id])
    @message.destroy
    if turbo_stream_request?
      render_turbo_stream
    else
      redirect_to "/messages", status: :see_other
    end
  end
end
