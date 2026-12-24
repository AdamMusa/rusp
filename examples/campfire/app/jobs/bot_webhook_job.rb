# Bot::WebhookJob: POSTs the message to the bot's webhook; a text/plain or
# text/html answer is posted back to the room as the bot.
class BotWebhookJob < Facet::Job
  def perform(args)
    bot = User.find_by(id: args["bot_id"].to_i)
    message = Message.find_by(id: args["message_id"].to_i)
    return if bot.nil? || message.nil?
    hook = Webhook.find_by(user_id: bot.id)
    return if hook.nil? || hook.url.to_s.empty?
    room = Room.find_by(id: message.room_id)
    return if room.nil?
    creator = message.creator
    payload = JSON.generate({
      "user" => { "id" => message.creator_id.to_i, "name" => creator.nil? ? "" : creator.name.to_s },
      "room" => { "id" => room.id.to_i, "name" => room.name.to_s, "path" => "/rooms/" + room.id.to_s + "/" + bot.bot_key + "/messages" },
      "message" => { "id" => message.id.to_i, "body" => { "html" => message.body_html, "plain" => message.plain_text_body.gsub("@" + bot.name.to_s, "").strip },
                     "path" => "/rooms/" + room.id.to_s + "/@" + message.id.to_s }
    })
    res = Facet::HTTP.post(hook.url.to_s, body: payload, headers: { "Content-Type" => "application/json" })
    return unless res.status == 200
    ct = res.headers["content-type"].to_s
    return unless ct.start_with?("text/plain") || ct.start_with?("text/html")
    text = res.body.to_s
    return if text.strip.empty?
    reply = Message.post!(room, bot, text, "")
    MessageBroadcasts.created(room, Facet::Controller.new.message_html(reply).to_s)
  rescue StandardError => e
    Facet.log("webhook #{args["bot_id"]}: #{e.message}")
  end
end
