# Authentication (Authentication, Authentication::SessionLookup), banned-IP
# blocking, version headers and the last room visited, as Campfire's
# ApplicationController concerns do them. Unsafe requests are checked with
# Fetch Metadata (Sec-Fetch-Site / Origin), not tokens, as in the original app.
class ApplicationController < Rusp::Controller
  protect_from_forgery using: :header_only

  before_action :set_version_headers
  before_action :reject_banned_ip
  before_action :require_authentication

  SESSION_COOKIE = "session_token"
  PERMANENT = 20 * 365 * 86_400

  private

  def set_version_headers
    h = headers
    h["X-Version"] = Campfire.app_version
    h["X-Rev"] = Campfire.git_revision
  end

  def reject_banned_ip
    return if request.get? || request.head?
    head :too_many_requests if Ban.banned?(request.remote_ip.to_s)
  end

  # ---- sessions ------------------------------------------------------------------

  def find_session_by_cookie
    token = cookies.signed[SESSION_COOKIE]
    return nil if token.nil? || token.empty?
    Session.find_by(token: token)
  end

  def restore_authentication
    raw = cookies[SESSION_COOKIE]
    return false if raw.nil? || raw.empty?
    v = Rusp::DB.version
    memo = RequestMemo.session(raw, v)
    unless memo.nil?
      @current_session = memo.session
      @current_user = memo.user
      return true
    end
    s = find_session_by_cookie
    return false if s.nil?
    u = User.find_by(id: s.user_id)
    return false if u.nil?
    resume_session(s)
    @current_session = s
    @current_user = u
    RequestMemo.remember_session(raw, v, s, u)
    true
  end

  def require_authentication
    return if restore_authentication
    return if bot_authentication
    session[:return_to_after_authenticating] = request.url.to_s if request.get?
    redirect_to "/session/new"
  end

  # The bot API: /rooms/:room_id/:bot_key/messages
  def bot_authentication
    key = params[:bot_key].to_s
    return false if key.empty?
    bot = User.authenticate_bot(key)
    return false if bot.nil?
    @current_user = bot
    @authenticated_by_bot = true
    true
  end

  def deny_bots
    head :forbidden if @authenticated_by_bot
  end

  def resume_session(s)
    s.resume(user_agent: request.user_agent.to_s, ip_address: request.remote_ip.to_s)
  end

  def start_new_session_for(user)
    s = Session.start!(user, user_agent: request.user_agent.to_s, ip_address: request.remote_ip.to_s)
    cookies.signed.set(SESSION_COOKIE, s.token.to_s, expires_in: PERMANENT, httponly: true, same_site: "Lax")
    @current_session = s
    @current_user = user
    s
  end

  def terminate_current_session
    s = @current_session
    s.destroy if s
    reset_session
    cookies.delete(SESSION_COOKIE)
    @current_session = nil
    @current_user = nil
  end

  def post_authenticating_url
    url = session[:return_to_after_authenticating]
    session.delete(:return_to_after_authenticating)
    url.nil? || url.to_s.empty? ? "/" : url.to_s
  end

  def redirect_signed_in_user_to_root
    redirect_to "/" if restore_authentication
  end

  # ---- authorization ---------------------------------------------------------------

  def ensure_can_administer
    head :forbidden unless current_user.can_administer?
  end

  # ---- rooms -------------------------------------------------------------------------

  def remember_last_room_visited
    cookies[:last_room] = { value: @room.id.to_s, expires_in: PERMANENT, httponly: false }
  end
end
