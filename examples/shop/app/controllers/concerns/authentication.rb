# Included in ApplicationController by `facet generate authentication`.
#
#   before_action :require_authentication            # in any controller
#   current_user / authenticated?                    # actions and views
module Authentication
  SESSION_COOKIE = "session_token"
  SESSION_TTL = 60 * 60 * 24 * 30

  def current_session
    return @current_session if @current_session_loaded
    @current_session_loaded = true
    raw = cookies.signed_get(SESSION_COOKIE)
    # (decoded as binary; SQLite would compare a binary bind as a BLOB)
    token = raw.nil? ? "" : raw.dup.force_encoding(Encoding::UTF_8)
    @current_session = token.empty? ? nil : Session.find_by(token: token)
  end

  def current_user
    return @current_user if @current_user_loaded
    @current_user_loaded = true
    s = current_session
    @current_user = s.nil? ? nil : User.find_by(id: s.user_id)
  end

  def authenticated?
    !current_user.nil?
  end

  def require_authentication
    return if authenticated?
    session[:return_to] = request.target if request.get?
    redirect_to "/sign_in", alert: "Please sign in first."
  end

  def after_authentication_url
    url = session[:return_to]
    session.delete(:return_to)
    url.nil? || url.empty? ? "/" : url
  end

  def start_new_session_for(user)
    s = Session.create(user_id: user.id, token: SecureRandom.urlsafe_base64(32),
                       ip_address: request.remote_ip, user_agent: request["user-agent"].to_s[0, 255])
    cookies.signed_set(SESSION_COOKIE, s.token.to_s, httponly: true, same_site: "Lax", expires_in: SESSION_TTL)
    session[:_csrf_token] = nil # a fresh CSRF token for the new identity
    @current_session = s
    @current_session_loaded = true
    @current_user = user
    @current_user_loaded = true
    s
  end

  def terminate_session
    s = current_session
    s.destroy if s
    cookies.delete(SESSION_COOKIE)
    @current_session = nil
    @current_user = nil
  end
end
