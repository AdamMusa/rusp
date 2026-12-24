# Campfire's view helpers (ApplicationHelper, RoomsHelper, Users::AvatarsHelper,
# TimeHelper, ...). They live on Facet::Controller, where compiled templates
# run, so pages and the partials broadcasts render both see them.
class Facet::Controller
  def current_user
    @current_user
  end

  def signed_in?
    !@current_user.nil?
  end

  def current_account
    a = @current_account
    return a if a
    a = Account.first
    @current_account = a
    a
  end

  # ---- assets ------------------------------------------------------------------------

  def asset_url(name)
    p = AssetPaths::PATHS[name]
    p.nil? ? "/assets/" + name : p
  end

  # image_tag "x.svg", size: 20, aria: { hidden: "true" }, class: "..."
  def img(name, size = nil, klass = nil, hidden = true, extra = "")
    s = +"<img"
    s << " class=\"" << klass << "\"" unless klass.nil?
    s << " aria-hidden=\"true\"" if hidden
    s << extra
    s << " src=\"" << asset_url(name) << "\""
    s << " width=\"" << size.to_s << "\" height=\"" << size.to_s << "\"" unless size.nil?
    s << " />"
    Facet.raw(s)
  end

  def importmap_tags
    Facet.raw(AssetPaths::IMPORTMAP_TAGS)
  end

  def stylesheet_tags
    Facet.raw(AssetPaths::STYLESHEET_TAGS)
  end

  # ---- layout ------------------------------------------------------------------------

  def page_title_tag
    Facet.raw("<title>" + Facet.escape_html(@page_title.nil? ? "Campfire" : @page_title.to_s) + "</title>")
  end

  def current_user_meta_tags
    u = @current_user
    return "" if u.nil?
    Facet.raw("<meta name=\"current-user-id\" content=\"" + u.id.to_s + "\" /><meta name=\"current-user-name\" content=\"" + Facet.escape_html(u.name.to_s) + "\" />")
  end

  def custom_styles_tag
    a = current_account
    return "" if a.nil? || a.custom_styles.nil?
    Facet.raw("<style data-turbo-track=\"reload\">" + a.custom_styles.to_s.gsub("</style", "<\\/style") + "</style>")
  end

  def body_classes
    list = []
    list << @body_class.to_s unless @body_class.nil?
    u = @current_user
    list << "admin" if !u.nil? && u.can_administer?
    list << "account-has-logo" if account_logo?
    list.join(" ")
  end

  def account_logo?
    a = current_account
    !a.nil? && !a.logo_attachment.nil?
  end

  def fresh_account_logo_path
    a = current_account
    a.nil? ? "/account/logo" : "/account/logo?v=" + Clock.number(a.updated_at.to_s)
  end

  def account_logo_tag(style = nil)
    Facet.raw("<figure class=\"account-logo avatar " + style.to_s + "\"><img alt=\"Account logo\" src=\"" + Facet.escape_html(fresh_account_logo_path) +
              "\" width=\"300\" height=\"300\" /></figure>")
  end

  def link_back_to(destination)
    Facet.raw("<a class=\"btn\" href=\"" + Facet.escape_html(destination) + "\">" + img("arrow-left.svg", 20).to_s +
              "<span class=\"for-screen-reader\">Go Back</span></a>")
  end

  def link_back
    back = request["referer"].to_s
    back = "/" if back.empty? || back == request.url.to_s
    link_back_to(back)
  end

  def last_room_visited
    u = @current_user
    return nil if u.nil?
    id = cookies[:last_room].to_s.to_i
    if id > 0
      m = Membership.find_by(user_id: u.id, room_id: id)
      return Room.find_by(id: id) unless m.nil?
    end
    ids = Membership.where(user_id: u.id).pluck(:room_id)
    ids.empty? ? nil : Room.where(id: ids).order(:created_at).first
  end

  def link_back_to_last_room_visited
    r = last_room_visited
    link_back_to(r.nil? ? "/" : "/rooms/" + r.id.to_s)
  end

  def version_badge
    Facet.raw("<span class=\"version-badge\">" + Facet.escape_html(Campfire.app_version) + "</span>")
  end

  # ---- forms -------------------------------------------------------------------------

  # button_to: a form (POST, or another method through _method) with one button.
  def button_form(url, inner, method: "post", klass: "", data: "", aria: "", form_class: "button_to", params: "")
    s = +"<form class=\"" << form_class << "\" method=\"post\" action=\"" << Facet.escape_html(url) << "\">"
    s << "<input type=\"hidden\" name=\"_method\" value=\"" << method << "\" autocomplete=\"off\" />" unless method == "post"
    s << params
    s << "<button class=\"" << klass << "\"" << aria << data << " type=\"submit\">" << inner.to_s << "</button></form>"
    Facet.raw(s)
  end

  # ---- people ------------------------------------------------------------------------

  def avatar_tag(user, extra = "")
    Facet.raw("<a title=\"" + Facet.escape_html(user.title) + "\" class=\"btn avatar\" data-turbo-frame=\"_top\" href=\"/users/" + user.id.to_s +
              "\"><img aria-hidden=\"true\"" + extra + " src=\"" + Facet.escape_html(user.avatar_path) + "\" width=\"48\" height=\"48\" /></a>")
  end

  def avatar_image(user, size = 48, extra = "")
    sz = size.nil? ? "" : " width=\"" + size.to_s + "\" height=\"" + size.to_s + "\""
    Facet.raw("<img aria-hidden=\"true\"" + extra + " src=\"" + Facet.escape_html(user.avatar_path) + "\"" + sz + " />")
  end

  # ---- rooms -------------------------------------------------------------------------

  def room_display_name(room)
    u = @current_user
    room.display_name(u.nil? ? 0 : u.id.to_i)
  end

  def local_datetime_tag(time, style, klass = nil)
    k = klass.nil? ? "" : " class=\"" + klass + "\""
    Facet.raw("<time" + k + " datetime=\"" + Clock.iso8601(time.to_s) + "\" data-local-time-target=\"" + style + "\"></time>")
  end

  def sidebar_turbo_frame_tag(src = nil)
    s = +"<turbo-frame id=\"user_sidebar\""
    s << " src=\"" << src << "\"" unless src.nil?
    s << " target=\"_top\" data-turbo-permanent=\"true\" data-controller=\"rooms-list read-rooms turbo-frame\" data-rooms-list-unread-class=\"unread\" " \
         "data-action=\"presence:present@window->rooms-list#read read-rooms:read->rooms-list#read turbo:frame-load->rooms-list#loaded refresh-room:visible@window->turbo-frame#reload\">"
    Facet.raw(s)
  end

  def can_create_rooms?
    u = @current_user
    return false if u.nil?
    a = current_account
    u.administrator? || a.nil? || !a.restrict_room_creation_to_administrators?
  end
end

class Facet::Controller
  # <turbo-cable-stream-source> for a stream name (turbo_stream_from), signed as turbo-rails signs it.
  def stream_source(name, channel = "Turbo::StreamsChannel")
    Facet.raw("<turbo-cable-stream-source channel=\"" + channel + "\" signed-stream-name=\"" +
              Facet.escape_html(Facet::RailsCompat.sign_stream(name)) + "\"></turbo-cable-stream-source>")
  end

  # turbo_stream_from Current.user, :rooms
  def user_stream_name(user, suffix)
    Facet::RailsCompat.gid_param("User", user.id.to_i) + ":" + suffix
  end
end

class Facet::Controller
  # users/sidebars/rooms/_shared.html.erb
  def shared_room_link(room, unread)
    "<a class=\"align-center gap room btn txt-nowrap" + (unread ? " unread" : "") + "\" style=\"--column-gap: 0.5em\" id=\"" + room.dom("list") +
      "\" data-rooms-list-target=\"room\" data-room-id=\"" + room.id.to_s + "\" data-badge-dot-target=\"unread\" data-sorted-list-target=\"item\" data-sorted-list-name=\"" +
      Facet.escape_html(room.name.to_s) + "\" href=\"/rooms/" + room.id.to_s + "\">\n  <span class=\"overflow-ellipsis\">" + Facet.escape_html(room.name.to_s) + "</span>\n</a>"
  end

  # users/sidebars/rooms/_direct.html.erb (membership of `user` in a direct room)
  def direct_room_link(membership, room, user)
    others = User.where(id: room.user_ids).where.not(id: user.id).order(:id).to_a
    members = others.empty? ? [user] : others
    s = +"<a class=\"direct" + (membership.unread? ? " unread" : "") + "\" id=\"" + room.dom("list") + "\" data-rooms-list-target=\"room\" data-room-id=\"" + room.id.to_s +
         "\" data-badge-dot-target=\"unread\" data-sorted-list-target=\"item\" data-sorted-list-number=\"" + Clock.epoch_ms(room.updated_at.to_s).to_s + "\" href=\"/rooms/" + room.id.to_s + "\">\n"
    if members.size > 1
      s << "    <div class=\"avatar__group\">\n"
      members.first(4).each { |mem| s << "        <span class=\"avatar\">\n          " << avatar_image(mem, 20).to_s << "\n        </span>\n" }
      s << "    </div>\n"
    else
      s << "    <span class=\"avatar\">\n      " << avatar_image(members[0], 48).to_s << "\n    </span>\n"
    end
    label = if members.size > 1
              Words.to_sentence(members.map { |mem| mem.name.to_s.split(" ").first(3).map { |w| w[0, 1].to_s.upcase }.join }, two: "+")
            else
              members[0].name.to_s.split(" ")[0].to_s
            end
    s << "\n    <span class=\"direct__author flex align-center gap max-width min-width border-radius txt-small\">\n      <span class=\"txt-nowrap overflow-ellipsis\">\n" \
         "        <span class=\"for-screen-reader\">Ping with</span>\n        " << Facet.escape_html(label) << "\n      </span>\n    </span>\n</a>"
    s
  end
end

class Facet::Controller
  INVOLVEMENT_LABELS = { "mentions" => "Notifying about @ mentions", "everything" => "Notifying about all messages",
                         "nothing" => "Notifications are off", "invisible" => "Notifications are off and room invisible in sidebar" }
  SHARED_INVOLVEMENTS = %w[mentions everything nothing invisible]
  DIRECT_INVOLVEMENTS = %w[everything nothing]

  # Rooms::InvolvementsHelper#button_to_change_involvement
  def involvement_button(room, involvement)
    order = room.direct? ? DIRECT_INVOLVEMENTS : SHARED_INVOLVEMENTS
    i = order.index(involvement)
    nxt = i.nil? || i + 1 >= order.size ? order[0].to_s : order[i + 1].to_s
    label_id = room.dom("involvement_label")
    inner = img("notification-bell-" + involvement + ".svg", 20).to_s + "<span class=\"for-screen-reader\" id=\"" + label_id + "\">" + INVOLVEMENT_LABELS[involvement].to_s + "</span>"
    button_form("/rooms/" + room.id.to_s + "/involvement?involvement=" + nxt, inner, method: "put", klass: "btn " + involvement,
                aria: " role=\"checkbox\" aria-checked=\"true\" aria-labelledby=\"" + label_id + "\" tabindex=\"0\"")
  end
end
