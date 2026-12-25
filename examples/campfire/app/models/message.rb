class Message < ApplicationRecord
  PAGE_SIZE = 40
  THUMBNAIL_MAX_WIDTH = 1200
  THUMBNAIL_MAX_HEIGHT = 800

  belongs_to :room
  belongs_to :creator, class_name: "User"
  has_many :boosts

  def to_param
    id.to_s
  end

  # dom_id(message) is message_<client_message_id>, as the original app's to_key makes it.
  def dom_key
    "message_" + client_message_id.to_s
  end

  # ---- body --------------------------------------------------------------------------

  def rich_text
    return @rich_text if @rich_text_loaded
    @rich_text_loaded = true
    @rich_text = RichText.find_by(record_type: "Message", record_id: id, name: "body")
  end

  def rich_text=(rt)
    @rich_text = rt
    @rich_text_loaded = true
  end

  def body_html
    rt = rich_text
    rt.nil? ? "" : rt.body.to_s
  end

  def attachment
    return @attachment if @attachment_loaded
    @attachment_loaded = true
    att = ActiveStorageAttachment.find_by(record_type: "Message", record_id: id, name: "attachment")
    @attachment = att.nil? ? nil : att.blob
  end

  def attachment=(blob)
    @attachment = blob
    @attachment_loaded = true
  end

  def attachment?
    !attachment.nil?
  end

  # A message just posted: no boosts yet; its author and room are in hand.
  def fresh!(creator_record, room_record)
    @fresh = true
    @known_creator = creator_record
    @known_room = room_record
  end

  def fresh?
    @fresh == true
  end

  def known_creator
    @known_creator
  end

  def known_room
    @known_room
  end

  def plain_text_body
    pt = @plain_text
    return pt if pt
    pt = compute_plain_text
    @plain_text = pt
    pt
  end

  def plain_text=(t)
    @plain_text = t
  end

  def compute_plain_text
    t = PlainText.from_html(body_html)
    return t unless t.empty?
    a = attachment
    a.nil? ? "" : a.filename.to_s
  end

  # "attachment", "sound" or "text"
  def content_type
    return "attachment" if attachment?
    return "sound" unless sound.nil?
    "text"
  end

  def sound
    m = plain_text_body.match(/\A\/play (\w+)\z/)
    m.nil? ? nil : Sound.find_by_name(m[1].to_s)
  end

  # The users mentioned in the body (the rich text's mention attachments).
  def mentioned_user_ids
    RichTextRenderer.mentioned_user_ids(body_html)
  end

  # ---- pages -------------------------------------------------------------------------

  def self.last_page(room_id)
    Message.where(room_id: room_id).order(created_at: :desc, id: :desc).limit(PAGE_SIZE).to_a.reverse
  end

  def self.page_before(room_id, message)
    Message.where(room_id: room_id).where("created_at < ?", message.created_at).order(created_at: :desc, id: :desc).limit(PAGE_SIZE).to_a.reverse
  end

  def self.page_after(room_id, message)
    Message.where(room_id: room_id).where("created_at > ?", message.created_at).order(created_at: :asc, id: :asc).limit(PAGE_SIZE).to_a
  end

  def self.page_around(room_id, message)
    page_before(room_id, message) + [message] + page_after(room_id, message)
  end

  def self.paged?(room_id)
    Message.where(room_id: room_id).count > PAGE_SIZE
  end

  # ---- writing -----------------------------------------------------------------------

  # A new message with its rich text, search entry and unread flags, in one
  # transaction (MessagesController#create, the bot API, webhook replies).
  def self.post!(room, creator, body_html, client_message_id, attachment: nil)
    msg = nil
    # Everything that needs no database is done before the write lock is taken.
    plain = PlainText.from_html(body_html.to_s)
    plain = attachment.filename.to_s if plain.empty? && !attachment.nil?
    cid = client_message_id.to_s
    cid = SecureRandom.uuid if cid.empty?
    transaction do
      now = Clock.now_db
      msg = Message.create!(room_id: room.id, creator_id: creator.id, client_message_id: cid, created_at: now, updated_at: now)
      body = body_html.to_s
      unless body.empty?
        rt = RichText.create!(record_type: "Message", record_id: msg.id, name: "body", body: body, created_at: now, updated_at: now)
        msg.rich_text = rt
      else
        msg.rich_text = nil
      end
      if attachment
        ActiveStorageAttachment.attach("Message", msg.id, "attachment", attachment)
        msg.attachment = attachment
      else
        msg.attachment = nil
      end
      msg.plain_text = plain
      Rusp::DB.write("INSERT INTO message_search_index(rowid, body) VALUES (?, ?)", [msg.id, plain])
      Rusp::DB.write("UPDATE rooms SET updated_at = ? WHERE id = ?", [now, room.id])
      msg.fresh!(creator, room)
      cutoff = Clock.db(Time.now.to_i - Membership::CONNECTION_TTL)
      Rusp::DB.write("UPDATE memberships SET unread_at = ?, updated_at = ? WHERE room_id = ? AND user_id <> ? AND unread_at IS NULL " \
                        "AND (involvement IS NULL OR involvement <> 'invisible') AND (connected_at IS NULL OR connected_at < ?)",
                        [now, now, room.id, creator.id, cutoff])
    end
    msg
  end

  def update_body!(body_html)
    now = Clock.now_db
    Message.transaction do
      rt = rich_text
      if rt.nil?
        self.rich_text = RichText.create!(record_type: "Message", record_id: id, name: "body", body: body_html, created_at: now, updated_at: now)
      else
        rt.update_columns(body: body_html, updated_at: now)
      end
      update_columns(updated_at: now)
      Rusp::DB.write("UPDATE message_search_index SET body = ? WHERE rowid = ?", [plain_text_body, id])
      Rusp::DB.write("UPDATE rooms SET updated_at = ? WHERE id = ?", [now, room_id])
    end
  end

  def destroy_fully!
    Message.transaction do
      Boost.where(message_id: id).delete_all
      RichText.where(record_type: "Message", record_id: id).delete_all
      ActiveStorageAttachment.where(record_type: "Message", record_id: id).delete_all
      Rusp::DB.write("DELETE FROM message_search_index WHERE rowid = ?", [id])
      Rusp::DB.write("DELETE FROM messages WHERE id = ?", [id])
      Rusp::DB.write("UPDATE rooms SET updated_at = ? WHERE id = ?", [Clock.now_db, room_id])
    end
  end

  def touch_now
    update_columns(updated_at: Clock.now_db)
  end
end
