# messages/_message.html.erb and its parts (MessagesHelper, the boosts and the
# attachment presentation), built as one string per message and kept per
# worker process: a message's markup is the same for every viewer (the
# client marks "mine", "mentioned" and day separators itself), so it is keyed
# by the message's and its author's updated_at (boosts touch the message).
class Rusp::Controller
  MESSAGE_FRAGMENTS = {} #: Hash[String, String]
  $campfire_fragment_bytes = 0

  def message_html(m)
    # keyed as the original app's `cache [ message, "presentation-v3" ]`: the message and its updated_at
    key = m.id.to_s + ":" + m.updated_at.to_s
    hit = MESSAGE_FRAGMENTS[key]
    return Rusp.raw(hit) if hit
    creator = m.known_creator
    creator = m.creator if creator.nil?
    html = creator.nil? ? unrenderable_message_html : build_message_html(m, creator)
    # 4 MB holds a few thousand messages' markup, far more than the pages
    # in use show; every post adds one, so the bound is what a busy room
    # costs each worker (32 MB took Campfire's posting run to 582 MB).
    if $campfire_fragment_bytes > 4 * 1024 * 1024
      MESSAGE_FRAGMENTS.clear
      $campfire_fragment_bytes = 0
    end
    MESSAGE_FRAGMENTS[key] = html
    $campfire_fragment_bytes += html.bytesize + key.bytesize
    Rusp.raw(html)
  end

  def messages_html(list)
    s = +""
    list.each { |m| s << message_html(m).to_s }
    Rusp.raw(s)
  end

  def unrenderable_message_html
    "<div class=\"message message--formatted message--failed center\">\n  <div class=\"message__body\">\n    <div class=\"message__body-content txt-align-center\">\n" \
      "      Failed to load message content\n    </div>\n  </div>\n</div>\n"
  end

  def build_message_html(m, creator)
    dom = m.dom_key
    id = m.id.to_s
    room_id = m.room_id.to_s
    ts = Clock.epoch_ms(m.created_at.to_s).to_s
    permalink = "/rooms/" + room_id + "/@" + id
    plain = m.plain_text_body
    emoji = Emoji.all_emoji?(plain) ? "message--emoji" : ""
    s = +""
    s << "<div id=\"" << dom << "\" class=\"message " << emoji << "\" data-controller=\"reply\" data-user-id=\"" << m.creator_id.to_s <<
      "\" data-message-id=\"" << id << "\" data-message-timestamp=\"" << ts << "\" data-message-updated-at=\"" << Clock.epoch_ms(m.updated_at.to_s).to_s <<
      "\" data-sort-value=\"" << ts << "\" data-messages-target=\"message\" data-search-results-target=\"message\" data-refresh-room-target=\"message\" data-reply-composer-outlet=\"#composer\">\n"
    s << "    <h2 class=\"message__day-separator\">" << local_datetime_tag(m.created_at, "date").to_s << "</h2>\n\n"
    s << "    <figure class=\"avatar message__avatar\">\n      " << avatar_tag(creator).to_s << "\n    </figure>\n\n"
    s << "    <turbo-frame id=\"edit_" << dom << "\">\n      <div class=\"message__body\">\n        <div class=\"message__body-content\">\n          <div class=\"message__meta\">\n"
    s << "            <h3 class=\"message__heading\">\n              <span class=\"message__author\" title=\"" << Rusp.escape_html(creator.title) << "\">\n"
    s << "                <strong data-reply-target=\"author\">" << Rusp.escape_html(creator.name.to_s) << "</strong>\n              </span>\n"
    s << "              <a target=\"_top\" class=\"message__permalink\" href=\"" << permalink << "\">" << local_datetime_tag(m.created_at, "time", "message__timestamp").to_s << "</a>\n"
    room = m.known_room
    room = m.room if room.nil?
    room_name = room.nil? ? "" : (room.direct? ? room.display_name(0) : room.name.to_s)
    s << "              <span class=\"message__room\">\n                <a target=\"_top\" data-reply-target=\"link\" href=\"" << permalink << "\">" << Rusp.escape_html(room_name) << "</a>\n              </span>\n            </h3>\n"
    s << message_actions_html(m, dom, id, room_id, permalink)
    s << "          </div>\n"
    s << "          <div id=\"presentation_" << dom << "\" dir=\"auto\" data-reply-target=\"body\" data-messages-target=\"body\">\n  " << message_presentation(m) << "\n</div>\n\n"
    s << boosts_html(m, dom, id)
    s << "        </div>\n      </div>\n    </turbo-frame>\n</div>\n"
    s
  end

  def message_actions_html(m, dom, id, room_id, permalink)
    s = +"\n<div class=\"message__actions\" data-controller=\"soft-keyboard\">\n  <details class=\"position-relative\" data-controller=\"popup\" " \
         "data-action=\"keydown.esc-&gt;popup#close toggle-&gt;popup#toggle click@document-&gt;popup#closeOnClickOutside\" data-popup-orientation-top-class=\"popup-orientation-top\">\n"
    s << "    <summary class=\"btn message__action-btn message__options-btn\">\n      " << img("menu-dots-horizontal.svg", 20, "colorize--black").to_s <<
      "\n      <span class=\"for-screen-reader\">Message options</span>\n    </summary>\n\n"
    s << "    <div class=\"message__actions-menu border shadow\" data-popup-target=\"menu\">\n      <div class=\"quick-boosts\">\n"
    Emoji::REACTIONS.each do |pair|
      ch = pair[0].to_s
      title = pair[1].to_s
      s << "          <form data-turbo-frame=\"boosting_" << dom << "\" data-action=\"popup#close\" action=\"/messages/" << id << "/boosts\" accept-charset=\"UTF-8\" method=\"post\">\n"
      s << "            <input type=\"hidden\" name=\"boost[content]\" id=\"boost_content\" value=\"" << ch << "\" />\n"
      s << "            <button name=\"button\" type=\"submit\" title=\"" << title << "\" class=\"btn message__action-btn\" data-emoji=\"" << ch << "\">\n"
      s << "              <figure class=\"margin-none boost-character\">" << ch << "</figure>\n              <span class=\"for-screen-reader\">" << title << "</span>\n</button></form>"
    end
    s << "\n        <a class=\"btn message__action-btn message__boost-btn\" data-turbo-frame=\"new_boost_" << dom << "\" data-action=\"soft-keyboard#open popup#close\" href=\"/messages/" << id << "/boosts/new\">\n"
    s << "          " << img("boost.svg", 20, "colorize--black").to_s << "\n          <span class=\"for-screen-reader\">New boost</span>\n</a>      </div>\n\n"
    s << "      <div class=\"flex flex-wrap border-top margin-block-start-half pad-block-start-half message__actions-grid\">\n"
    a = m.attachment
    if a
      dl = blob_path(a, "attachment")
      s << "          <a class=\"btn message__action-btn center full-width hide-in-ios-pwa\" title=\"Download\" aria-label=\"Download\" href=\"" << Rusp.escape_html(dl) << "\">\n            " <<
        img("download.svg", 20, "colorize--black").to_s << "\n</a>\n"
      s << "          <button class=\"btn message__action-btn center full-width\" data-controller=\"web-share\" data-action=\"web-share#share\" data-web-share-files-value=\"" <<
        Rusp.escape_html(blob_path(a, "")) << "\" data-web-share-title-value=\"" << Rusp.escape_html(a.filename.to_s) << "\" title=\"Share\" aria-label=\"Share\">\n            " <<
        img("share.svg", 20, "colorize--black").to_s << "\n</button>\n"
    else
      s << "          <button class=\"btn message__action-btn center full-width\" data-action=\"reply#reply\" title=\"Reply\" aria-label=\"Reply\">\n            " <<
        img("reply.svg", 20, "colorize--black").to_s << "\n</button>\n"
    end
    s << "        <button class=\"btn message__action-btn center full-width\" title=\"Copy link\" aria-label=\"Copy link\" data-controller=\"copy-to-clipboard\" data-action=\"copy-to-clipboard#copy\" " \
         "data-copy-to-clipboard-success-class=\"btn--success\" data-copy-to-clipboard-url-value=\"" << permalink << "\">\n          " <<
      img("link.svg", 20, "colorize--black").to_s << "\n</button>\n"
    s << "        <a class=\"btn message__action-btn center full-width message__edit-btn\" data-turbo-frame=\"edit_" << dom << "\" title=\"Edit\" aria-label=\"Edit\" href=\"/rooms/" << room_id <<
      "/messages/" << id << "/edit\">\n          " << img("pencil.svg", 20, "colorize--black").to_s << "\n</a>      </div>\n    </div>\n</details></div>\n\n"
    s
  end

  def boosts_html(m, dom, id)
    s = +"          <turbo-frame id=\"boosting_" << dom << "\">\n  <div class=\"boosts flex flex-wrap align-center gap full-width\" style=\"--column-gap: 0.4ch; --row-gap: 0\"\n" \
         "      data-controller=\"turbo-streaming\" data-action=\"turbo:submit-start->turbo-streaming#unsubscribe\">\n"
    s << "    <div class=\"flex-inline flex-wrap gap\" id=\"boosts_" << dom << "\" data-turbo-streaming-target=\"container\">\n      "
    Boost.where(message_id: m.id).order(:created_at, :id).to_a.each { |b| s << boost_html(b, m) } unless m.fresh?
    s << "\n    </div>\n\n    <turbo-frame id=\"new_boost_" << dom << "\">\n      <div class=\"flex-inline message__boost-inline\" data-controller=\"soft-keyboard\">\n"
    s << "        <a class=\"boost__action txt-small btn\" action=\"soft-keyboard#open\" href=\"/messages/" << id << "/boosts/new\">\n          " << img("boost.svg", 20).to_s <<
      "\n          <span class=\"for-screen-reader\">Add a boost</span>\n</a>      </div>\n</turbo-frame>  </div>\n</turbo-frame>\n"
    s
  end

  def boost_html(b, m)
    booster = b.booster
    return "" if booster.nil?
    label = Rusp.escape_html(booster.name.to_s + " boosted " + b.content.to_s)
    s = +"<div id=\"boost_" << b.id.to_s << "\"\n      class=\"boost boost-item flex-inline postion--relative max-width align-center fill-white gap\"\n" \
         "      data-controller=\"boost-delete\" data-boost-delete-perform-class=\"boost--deleting\" data-boost-delete-reveal-class=\"expanded\" data-boost-delete-booster-id-value=\"" << booster.id.to_s << "\">\n"
    s << "    <figure class=\"avatar boost__avatar flex-item-no-shrink\">\n      " << avatar_tag(booster, " aria-label=\"" + label + "\"").to_s << "\n    </figure>\n\n"
    s << "    <span role=\"button\" class=\"txt-small" << (b.all_emoji? ? " txt-medium" : "") << "\" data-action=\"click->boost-delete#reveal keydown.enter->boost-delete#reveal:prevent\" data-boost-delete-target=\"content\">" <<
      Rusp.escape_html(b.content.to_s) << "</span>\n\n    "
    s << button_form("/messages/" + m.id.to_s + "/boosts/" + b.id.to_s, img("minus.svg", 20).to_s + "\n      <span class=\"for-screen-reader\">Delete this boost</span>\n",
                     method: "delete", klass: "btn btn--negative flex-item-justify-end boost__delete", data: " data-action=\"boost-delete#perform\" data-boost-delete-target=\"button\"").to_s
    s << "\n  </div>\n  <span id=\"delete_boost_accessible_label\" class=\"for-screen-reader\">Press enter to delete this boost</span>\n"
    s
  end

  # ---- presentation (MessagesHelper#message_presentation) -------------------------------

  def message_presentation(m)
    case m.content_type
    when "attachment" then attachment_presentation(m)
    when "sound" then sound_presentation(m)
    else RichTextRenderer.render(m.body_html)
    end
  end

  def sound_presentation(m)
    sound = m.sound
    return "" if sound.nil?
    s = +"<div class=\"sound\" data-controller=\"sound\" data-action=\"messages:play-&gt;sound#play\" data-sound-url-value=\"" << asset_url(sound.asset_path) << "\">"
    s << "<button class=\"btn btn--plain\" data-action=\"sound#play\">🔊</button>"
    if sound.image?
      s << "<img class=\"align--middle\" src=\"" << asset_url(sound.image) << "\" width=\"" << sound.width.to_s << "\" height=\"" << sound.height.to_s << "\" />"
    else
      s << Rusp.escape_html(sound.text)
    end
    s << "</div>"
    s
  end

  # /rails/active_storage/blobs/redirect/... in the original app; here the blob by id and key.
  def blob_path(blob, disposition)
    p = "/files/" + blob.id.to_s + "/" + blob.key.to_s + "/" + Campfire.url_encode(blob.filename.to_s)
    disposition.empty? ? p : p + "?disposition=" + disposition
  end

  def representation_path(blob)
    "/files/" + blob.id.to_s + "/" + blob.key.to_s + "/representation"
  end

  def attachment_presentation(m)
    a = m.attachment
    return "" if a.nil?
    if a.video?
      d = preview_dimensions(a)
      return media_box(d[0], d[1], "<video src=\"" + Rusp.escape_html(blob_path(a, "")) + "\" poster=\"" + representation_path(a) +
                       "\" controls=\"controls\" preload=\"none\" width=\"100%\" height=\"100%\" class=\"message__attachment\"></video>")
    end
    if a.image? && !a.content_type.to_s.include?("bmp")
      d = preview_dimensions(a)
      w = d[0]
      h = d[1]
      dims = w.nil? ? "" : " width=\"" + w.to_s + "\" height=\"" + h.to_s + "\""
      inner = "<a class=\"flex\" data-lightbox-target=\"image\" data-action=\"lightbox#open\" data-lightbox-url-value=\"" + Rusp.escape_html(blob_path(a, "attachment")) +
              "\" href=\"" + Rusp.escape_html(blob_path(a, "")) + "\"><img src=\"" + representation_path(a) + "\"" + dims + " class=\"message__attachment\" loading=\"lazy\" /></a>"
      return media_box(w, h, inner)
    end
    name = Rusp.escape_html(a.filename.to_s)
    dl = Rusp.escape_html(blob_path(a, "attachment"))
    s = +"<div class=\"flex-inline align-center gap-half\">" << img("common-file-text.svg", 22, "colorize--black").to_s << "<span>" << name << "</span>"
    s << "<a class=\"btn message__action-btn hide-in-ios-pwa\" style=\"--width: auto;\" href=\"" << dl << "\">" << img("download.svg", 20).to_s <<
      "<span class=\"for-screen-reader\">Download " << name << "</span></a>"
    s << "<button class=\"btn message__action-btn\" style=\"--width: auto;\" data-controller=\"web-share\" data-action=\"web-share#share\" data-web-share-files-value=\"" << dl << "\">" <<
      img("share.svg", 20).to_s << "<span class=\"for-screen-reader\">Share " << name << "</span></button></div>"
    s
  end

  def media_box(w, h, inner)
    if w.nil? || h.nil? || h.to_f == 0.0
      "<div class=\"max-inline-size center overflow-clip\">" + inner + "</div>"
    else
      ratio = w.to_f / h.to_f
      "<div class=\"max-inline-size center flex overflow-clip\" style=\"width: " + (w.to_f / 2).to_s + "px; aspect-ratio: " + ratio.to_s + ";\">" + inner + "</div>"
    end
  end

  def preview_dimensions(a)
    w = a.width
    h = a.height
    return [nil, nil] if w.nil? || h.nil?
    return [w, h] if w <= Message::THUMBNAIL_MAX_WIDTH && h <= Message::THUMBNAIL_MAX_HEIGHT
    wf = Message::THUMBNAIL_MAX_WIDTH.to_f / w
    hf = Message::THUMBNAIL_MAX_HEIGHT.to_f / h
    f = wf < hf ? wf : hf
    [(w * f).to_i, (h * f).to_i]
  end
end

class Rusp::Controller
  # RichTextHelper#editable_body: the stored body, for the editor's value.
  def editable_body(m)
    m.body_html
  end
end
