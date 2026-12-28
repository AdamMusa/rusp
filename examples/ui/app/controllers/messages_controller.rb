# A Turbo Streams flow: the form posts with Turbo (Accept: turbo-stream),
# the new message reaches every open page through the model's broadcast
# over the WebSocket, and the response resets the form and the counter.
# A plain form post (no Turbo) is redirected.
class MessagesController < ApplicationController
  def index
    @messages = Message.order(:id).to_a
  end

  def create
    @message = Message.new(params.require(:message).permit(:body))
    @message.room = "lobby"
    respond_to do |format|
      if @message.save
        format.html { redirect_to "/messages" }
        format.turbo_stream do
          render turbo_stream: [turbo_stream.update("message_count", html: Message.count.to_s),
                                turbo_stream.replace("message_form", partial: "messages/form", locals: { message: Message.new })]
        end
      else
        format.turbo_stream do
          render turbo_stream: turbo_stream.replace("message_form", partial: "messages/form", locals: { message: @message }),
                 status: :unprocessable_entity
        end
      end
    end
  end

  # format.turbo_stream renders app/views/messages/destroy.turbo_stream.erb
  def destroy
    @message = Message.find(params[:id])
    @message.destroy
    respond_to do |format|
      format.html { redirect_to "/messages", status: :see_other }
      format.turbo_stream
    end
  end
end
