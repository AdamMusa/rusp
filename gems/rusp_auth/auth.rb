# Rusp::Auth: sign up, sign in and out, password reset, email confirmation,
# two-factor sign-in and magic links, mounted in config/routes.rb:
#
#   mount Rusp::Auth => "/"                                   # every feature
#   mount Rusp::Auth => "/", only: [:sign_in, :sign_up, :passwords]
#   mount Rusp::Auth => "/users"                              # /users/sign_in ...
#
# The routes keep their names wherever they are mounted (sign_in_path,
# sign_up_path, sign_out_path, new_password_path, edit_password_path,
# new_confirmation_path, confirmation_path, two_factor_path,
# two_factor_challenge_path, two_factor_recovery_codes_path,
# new_magic_link_path, magic_link_path). Settings, in
# config/initializers/auth.rb:
#
#   Rusp::Auth.setup do |c|
#     c.two_factor = false            # no /two_factor routes, no challenge at sign-in
#     c.magic_links = false
#     c.password_length = 12..128
#     c.sign_in_after_reset = true    # a password reset signs the user in
#   end
#
# The controllers (Rusp::Auth::SessionsController ...) and their views
# (app/views/auth/...) are this gem's; an app file of the same name
# replaces one: `rusp generate auth:views` and `rusp generate
# auth:controllers` write them. Rusp::Auth::Controller is included in the
# app's ApplicationController, so a method defined there (say
# after_sign_in_path_for) is the one that runs.
require "rusp/routing/mounts" # (Rusp core: Router#rusp_mount_source; rusp's lib/ is on the load path)

module Rusp
  module Auth
    # The features, in the order their routes are drawn.
    FEATURES = %w[sign_in sign_up passwords confirmations two_factor magic_links]

    class Config
      attr_accessor :sign_up, :passwords, :confirmations, :two_factor, :magic_links, :sign_in_after_reset #: bool
      attr_accessor :password_min, :password_max, :session_ttl #: Integer
      attr_accessor :two_factor_issuer #: String

      def initialize
        @sign_up = true
        @passwords = true
        @confirmations = true
        @two_factor = true
        @magic_links = true
        @sign_in_after_reset = false
        @password_min = 8
        @password_max = 128
        @session_ttl = 60 * 60 * 24 * 30
        @two_factor_issuer = "Rusp"
      end

      # c.password_length = 12..128
      def password_length=(range)
        @password_min = range.first
        @password_max = range.last
      end
    end

    CONFIG = Config.new
    # [the mount's path prefix ("" at "/"), each feature drawn "1" or "0"]
    MOUNT = ["", "0", "0", "0", "0", "0", "0"]

    # Rusp::Auth.setup { |c| c.two_factor = false }
    def self.setup
      yield CONFIG
      nil
    end

    # Is the feature on: mounted with it (only:) and not turned off?
    #: (String) -> bool
    def self.on?(feature)
      i = FEATURES.index(feature)
      return false if i.nil?
      return false if MOUNT[i + 1] != "1"
      case feature
      when "sign_up" then CONFIG.sign_up == true
      when "passwords" then CONFIG.passwords == true
      when "confirmations" then CONFIG.confirmations == true
      when "two_factor" then CONFIG.two_factor == true
      when "magic_links" then CONFIG.magic_links == true
      else true
      end
    end

    # A path of the mounted feature set: Rusp::Auth.path("/sign_in").
    #: (String) -> String
    def self.path(p)
      MOUNT[0] + p
    end

    # `mount Rusp::Auth => "/"` (only: the features to draw).
    def self.rusp_mount(r, at, only: nil)
      pre = at == "/" ? "" : at.to_s.chomp("/")
      MOUNT[0] = pre
      want = only.nil? ? FEATURES : only.map { |x| x.to_s }
      FEATURES.each_with_index { |f, i| MOUNT[i + 1] = want.include?(f) ? "1" : "0" }
      r.rusp_mount_source("Rusp::Auth")
      if on?("sign_in")
        r.get pre + "/sign_in", to: "sessions#new", as: "sign_in"
        r.post pre + "/sign_in", to: "sessions#create"
        r.delete pre + "/sign_out", to: "sessions#destroy", as: "sign_out"
      end
      if on?("sign_up")
        r.get pre + "/sign_up", to: "registrations#new", as: "sign_up"
        r.post pre + "/sign_up", to: "registrations#create"
      end
      if on?("passwords")
        r.get pre + "/passwords/new", to: "passwords#new", as: "new_password"
        r.post pre + "/passwords", to: "passwords#create"
        r.get pre + "/passwords/:token/edit", to: "passwords#edit", as: "edit_password"
        r.patch pre + "/passwords/:token", to: "passwords#update"
      end
      if on?("confirmations")
        r.get pre + "/confirmations/new", to: "confirmations#new", as: "new_confirmation"
        r.post pre + "/confirmations", to: "confirmations#create"
        r.get pre + "/confirmations/:token", to: "confirmations#show", as: "confirmation"
      end
      if on?("two_factor")
        r.get pre + "/two_factor", to: "two_factor#show", as: "two_factor"
        r.post pre + "/two_factor", to: "two_factor#create"
        r.delete pre + "/two_factor", to: "two_factor#destroy"
        r.post pre + "/two_factor/recovery_codes", to: "two_factor#regenerate", as: "two_factor_recovery_codes"
        r.get pre + "/two_factor/challenge", to: "two_factor#challenge", as: "two_factor_challenge"
        r.post pre + "/two_factor/challenge", to: "two_factor#verify"
      end
      if on?("magic_links")
        r.get pre + "/magic_links/new", to: "magic_links#new", as: "new_magic_link"
        r.post pre + "/magic_links", to: "magic_links#create"
        r.get pre + "/magic_links/:token", to: "magic_links#show", as: "magic_link"
        r.post pre + "/magic_links/:token", to: "magic_links#consume"
      end
      r.rusp_mount_source("")
      nil
    end

    # Included in the app's ApplicationController (by `rusp build`, when the
    # routes mount Rusp::Auth): the signed-in user, the session, and
    # the helpers and redirect hooks under their usual names. A method of the same
    # name in the app's ApplicationController wins.
    #
    #   before_action :authenticate_user!      # (or :require_authentication)
    #   before_action :require_confirmed_email
    #   current_user / user_signed_in? / authenticated?
    #   after_sign_in_path_for(user), after_sign_up_path_for(user),
    #   after_sign_out_path_for(scope), stored_location_for(scope)
    module Controller
      SESSION_COOKIE = "session_token"
      TWO_FACTOR_WINDOW = 5 * 60 # between the password and the code

      def current_session
        return @current_session if @current_session_loaded
        @current_session_loaded = true
        raw = cookies.signed_get(SESSION_COOKIE)
        # (decoded as binary; SQLite would compare a binary bind as a BLOB)
        token = raw.nil? ? "" : raw.dup.force_encoding(Encoding::UTF_8)
        s = token.empty? ? nil : ::Session.find_by(token: token)
        if s
          born = Rusp.to_utc_time(s.created_at)
          if born && Time.now.to_i - born.to_i > Rusp::Auth::CONFIG.session_ttl.to_i
            s.destroy
            s = nil
          end
        end
        @current_session = s
      end

      def current_user
        return @current_user if @current_user_loaded
        @current_user_loaded = true
        s = current_session
        @current_user = s.nil? ? nil : ::User.find_by(id: s.user_id)
      end

      def authenticated?
        !current_user.nil?
      end

      def user_signed_in?
        authenticated?
      end

      def require_authentication
        return if authenticated?
        store_location_for(:user, request.target) if request.get?
        redirect_to Rusp::Auth.path("/sign_in"), alert: "Please sign in first."
      end

      def authenticate_user!
        require_authentication
      end

      def require_confirmed_email
        return require_authentication unless authenticated?
        return if current_user.email_confirmed?
        redirect_to Rusp::Auth.path("/confirmations/new"), alert: "Please confirm your email address first."
      end

      # The redirect hooks: where sign-in, sign-up and sign-out send a user.
      # Define one in ApplicationController to change it.
      def after_sign_in_path_for(resource)
        stored_location_for(:user) || "/"
      end

      # (the name the generated authentication's controllers use)
      def after_authentication_url
        after_sign_in_path_for(current_user)
      end

      def after_sign_up_path_for(resource)
        "/"
      end

      def after_sign_out_path_for(scope)
        Rusp::Auth.path("/sign_in")
      end

      # The page a visitor asked for before signing in (require_authentication keeps it).
      def stored_location_for(scope)
        url = session[:return_to]
        session.delete(:return_to)
        url.nil? || url.to_s.empty? ? nil : url.to_s
      end

      def store_location_for(scope, location)
        session[:return_to] = location.to_s
      end

      # remember: true keeps the browser signed in for the session's lifetime;
      # otherwise the cookie ends with the browser session.
      def start_new_session_for(user, remember: false)
        s = ::Session.create(user_id: user.id, token: SecureRandom.urlsafe_base64(32),
                           ip_address: request.remote_ip, user_agent: request["user-agent"].to_s[0, 255])
        if remember
          cookies.signed_set(SESSION_COOKIE, s.token.to_s, httponly: true, same_site: "Lax",
                             expires_in: Rusp::Auth::CONFIG.session_ttl.to_i, secure: request.ssl?)
        else
          cookies.signed_set(SESSION_COOKIE, s.token.to_s, httponly: true, same_site: "Lax", secure: request.ssl?)
        end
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

      # Password checked, code still to come (two-factor sign-in).
      def start_two_factor_challenge(user, remember)
        session[:otp_user_id] = user.id.to_s
        session[:otp_started_at] = Time.now.to_i.to_s
        session[:otp_remember] = remember ? "1" : "0"
      end

      def two_factor_pending_user
        id = session[:otp_user_id].to_s
        return nil if id.empty?
        return nil if Time.now.to_i - session[:otp_started_at].to_i > TWO_FACTOR_WINDOW
        ::User.find_by(id: id.to_i)
      end

      def clear_two_factor_challenge
        session.delete(:otp_user_id)
        session.delete(:otp_started_at)
        session.delete(:otp_remember)
      end

      # Does this sign-in go on to the code? (two-factor on, and on for the user)
      def two_factor_challenge_for?(user)
        Rusp::Auth.on?("two_factor") && user.two_factor_enabled?
      end

      # Absolute URL for mailed links: RUSP_HOST (set it in production, so a
      # forged Host header cannot redirect them), else this request's host.
      def auth_url(path)
        h = ENV["RUSP_HOST"].to_s
        return request.base_url + path if h.empty?
        (h.start_with?("http://") || h.start_with?("https://") ? h : "https://" + h) + path
      end

      def send_email_confirmation(user)
        return unless Rusp::Auth.on?("confirmations")
        ::AuthenticationMailer.new.email_confirmation(user, auth_url(Rusp::Auth.path("/confirmations/#{user.email_confirmation_token}"))).deliver_later
      end
    end
  end
end
