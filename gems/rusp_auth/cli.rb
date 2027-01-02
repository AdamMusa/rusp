# Authentication generators (see docs/app-services.md, "Authentication"):
#
#   rusp generate authentication     users, sessions, sign up/in/out, remember me,
#                                     email confirmation, password reset, TOTP
#                                     two-factor with recovery codes, rate limits
#   rusp generate oauth github google   "Sign in with ..." (Rusp::OAuth) on top of it
#
# Everything is written into the app as ordinary code the developer owns
# and is compiled like the rest of the app.
module RuspCLI
  AUTH_ROUTES = "  get \"/sign_up\", to: \"registrations#new\", as: \"sign_up\"\n" \
                "  post \"/sign_up\", to: \"registrations#create\"\n" \
                "  get \"/sign_in\", to: \"sessions#new\", as: \"sign_in\"\n" \
                "  post \"/sign_in\", to: \"sessions#create\"\n" \
                "  delete \"/sign_out\", to: \"sessions#destroy\", as: \"sign_out\"\n" \
                "  get \"/passwords/new\", to: \"passwords#new\", as: \"new_password\"\n" \
                "  post \"/passwords\", to: \"passwords#create\"\n" \
                "  get \"/passwords/:token/edit\", to: \"passwords#edit\", as: \"edit_password\"\n" \
                "  patch \"/passwords/:token\", to: \"passwords#update\"\n" \
                "  get \"/confirmations/new\", to: \"confirmations#new\", as: \"new_confirmation\"\n" \
                "  post \"/confirmations\", to: \"confirmations#create\"\n" \
                "  get \"/confirmations/:token\", to: \"confirmations#show\", as: \"confirmation\"\n" \
                "  get \"/two_factor\", to: \"two_factor#show\", as: \"two_factor\"\n" \
                "  post \"/two_factor\", to: \"two_factor#create\"\n" \
                "  delete \"/two_factor\", to: \"two_factor#destroy\"\n" \
                "  post \"/two_factor/recovery_codes\", to: \"two_factor#regenerate\", as: \"two_factor_recovery_codes\"\n" \
                "  get \"/two_factor/challenge\", to: \"two_factor#challenge\", as: \"two_factor_challenge\"\n" \
                "  post \"/two_factor/challenge\", to: \"two_factor#verify\"\n" \
                "  get \"/magic_links/new\", to: \"magic_links#new\", as: \"new_magic_link\"\n" \
                "  post \"/magic_links\", to: \"magic_links#create\"\n" \
                "  get \"/magic_links/:token\", to: \"magic_links#show\", as: \"magic_link\"\n" \
                "  post \"/magic_links/:token\", to: \"magic_links#consume\"\n"

  # The authentication settings (gem rusp_auth): a plain initializer.
  AUTH_CONFIG = "config/initializers/auth.rb"

  def self.gen_authentication
    need_app!
    if File.exist?("app/models/user.rb")
      say "        skip  app/models/user.rb (exists: it needs email, password_digest, email_confirmed_at,\n" \
          "              otp_secret, otp_required, otp_last_step, otp_recovery_codes and magic_link_nonce columns;\n" \
          "              an admin boolean makes a user a superuser for the admin)"
    else
      write_migration(migration_version, "create_users", <<~RUBY) # (cli/rusp.rb)
        create_table :users do |t|
          t.string :email, null: false
          t.string :password_digest, null: false
          t.datetime :email_confirmed_at
          t.string :otp_secret
          t.boolean :otp_required, null: false, default: false
          t.integer :otp_last_step, null: false, default: 0
          t.text :otp_recovery_codes
          t.integer :magic_link_nonce, null: false, default: 0
          t.boolean :admin, null: false, default: false
          t.timestamps
        end
        add_index :users, :email, unique: true
      RUBY
      write("app/models/user.rb", AUTH_USER_MODEL)
    end
    # (again, as after `rusp new`, which adds authentication: one sessions table)
    sessions = Dir.glob("db/migrate/*_create_sessions.rb").first
    if sessions
      say "        skip  #{sessions} (exists)"
    else
      write_migration(migration_version, "create_sessions", <<~RUBY)
        create_table :sessions do |t|
          t.references :user
          t.string :token, null: false
          t.string :ip_address
          t.string :user_agent
          t.timestamps
        end
        add_index :sessions, :token, unique: true
      RUBY
    end
    write("app/models/session.rb", <<~'RUBY')
      # A signed-in browser. The cookie holds a signed random token; deleting
      # the row signs that browser out.
      class Session < ApplicationRecord
        belongs_to :user
      end
    RUBY
    write("app/controllers/concerns/authentication.rb", AUTH_CONCERN)
    src = File.read("app/controllers/application_controller.rb")
    unless src.include?("include Authentication")
      src = src.sub(/(class ApplicationController < [\w:]+\n)/) { |m| m + "  include Authentication\n" }
      File.write("app/controllers/application_controller.rb", src)
      status("update", "app/controllers/application_controller.rb (include Authentication)")
    end
    write("app/controllers/sessions_controller.rb", AUTH_SESSIONS_CONTROLLER)
    write("app/controllers/registrations_controller.rb", AUTH_REGISTRATIONS_CONTROLLER)
    write("app/controllers/passwords_controller.rb", AUTH_PASSWORDS_CONTROLLER)
    write("app/controllers/confirmations_controller.rb", AUTH_CONFIRMATIONS_CONTROLLER)
    write("app/controllers/two_factor_controller.rb", AUTH_TWO_FACTOR_CONTROLLER)
    write("app/controllers/magic_links_controller.rb", AUTH_MAGIC_LINKS_CONTROLLER)
    write("app/mailers/authentication_mailer.rb", AUTH_MAILER)
    write("app/views/sessions/new.html.erb", AUTH_VIEW_SIGN_IN)
    write("app/views/registrations/new.html.erb", AUTH_VIEW_SIGN_UP)
    write("app/views/passwords/new.html.erb", AUTH_VIEW_PASSWORD_NEW)
    write("app/views/passwords/edit.html.erb", AUTH_VIEW_PASSWORD_EDIT)
    write("app/views/confirmations/new.html.erb", AUTH_VIEW_CONFIRMATION_NEW)
    write("app/views/two_factor/show.html.erb", AUTH_VIEW_TWO_FACTOR_SHOW)
    write("app/views/two_factor/recovery_codes.html.erb", AUTH_VIEW_RECOVERY_CODES)
    write("app/views/two_factor/challenge.html.erb", AUTH_VIEW_CHALLENGE)
    write("app/views/magic_links/new.html.erb", AUTH_VIEW_MAGIC_LINK_NEW)
    write("app/views/magic_links/show.html.erb", AUTH_VIEW_MAGIC_LINK_SHOW)
    # (an app with tests, or one rusp new makes: its tests start with these;
    # rusp new -T leaves them out, gen_skipped?)
    if Dir.exist?("test") || $rusp_auth_quiet
      write("test/integration/authentication_test.rb", AUTH_TEST)
    end
    add_route(AUTH_ROUTES)
    return if $rusp_auth_quiet # (rusp new says what comes next)
    say "\nAuthentication added: sign up, sign in (remember me, rate limited), email confirmation,\n" \
        "password reset and two-factor sign-in (/two_factor). Protect a controller with\n" \
        "`before_action :require_authentication` (or :require_confirmed_email); `current_user`\n" \
        "works in actions and views. Set RUSP_HOST in production (the host mailed links use).\n" \
        "Run `rusp build`."
  end

  AUTH_USER_MODEL = <<~'RUBY'
    class User < ApplicationRecord
      include Rusp::SecurePassword
      has_many :sessions, dependent: :destroy
      encrypts :otp_secret

      validates :email, presence: true, uniqueness: true, format: { with: /\A[^@\s]+@[^@\s]+\z/ }
      validate :password_is_acceptable
      before_validation :normalize_email

      PASSWORD_RESET_TTL = 15 * 60
      EMAIL_CONFIRMATION_TTL = 3 * 24 * 3600
      MAGIC_LINK_TTL = 15 * 60

      # A signed, expiring token for a password reset link. It is bound to
      # the password digest, so it stops working once used.
      def password_reset_token(expires_in = PASSWORD_RESET_TTL)
        auth_token("password_reset", expires_in)
      end

      def self.find_by_password_reset_token(token)
        find_by_auth_token("password_reset", token)
      end

      # A signed, expiring token for the email confirmation link, bound to
      # the address (changing it invalidates older links).
      def email_confirmation_token(expires_in = EMAIL_CONFIRMATION_TTL)
        auth_token("email_confirmation", expires_in)
      end

      def self.find_by_email_confirmation_token(token)
        find_by_auth_token("email_confirmation", token)
      end

      # A signed, expiring sign-in link (passwordless), bound to
      # magic_link_nonce: consume_magic_link! moves the nonce, so a link
      # signs in once.
      def magic_link_token(expires_in = MAGIC_LINK_TTL)
        auth_token("magic_link", expires_in)
      end

      def self.find_by_magic_link_token(token)
        find_by_auth_token("magic_link", token)
      end

      # One conditional UPDATE: of two requests with the same link, one wins.
      def consume_magic_link!(nonce)
        User.where(id: id, magic_link_nonce: nonce).update_all(magic_link_nonce: nonce + 1) == 1
      end

      def email_confirmed?
        !email_confirmed_at.nil? && !email_confirmed_at.to_s.empty?
      end

      # The consume steps below are one conditional UPDATE each, checked by
      # its changed-row count: of two requests using the same code or link at
      # once, exactly one wins (a read, then a write, would let both pass).
      def confirm_email!
        return false if email_confirmed?
        now = Time.now.utc.strftime("%Y-%m-%d %H:%M:%S")
        won = User.where(id: id, email_confirmed_at: nil).update_all(email_confirmed_at: now) == 1
        write_attribute("email_confirmed_at", now)
        won
      end

      # Marks TOTP time step `step` used; false when this or a later step
      # already was (a replay, or a concurrent request with the same code).
      def consume_otp_step!(step)
        User.where(id: id).where("otp_last_step < ?", step).update_all(otp_last_step: step) == 1
      end

      # Swaps the stored recovery-code digests `before` for `after` (one code
      # fewer); false when another request changed them first.
      def consume_recovery_codes!(before, after)
        User.where(id: id, otp_recovery_codes: before).update_all(otp_recovery_codes: after) == 1
      end

      # Sets the new password digest only if the digest is still `before`
      # (the one the reset token was bound to): the token works once.
      def reset_password_digest!(before)
        User.where(id: id, password_digest: before).update_all(password_digest: password_digest.to_s) == 1
      end

      def two_factor_enabled?
        otp_required == true
      end

      # "<id>.<expiry>.<hmac>": the HMAC covers the purpose, the id, the
      # expiry and the value the token is bound to.
      def auth_token(purpose, expires_in)
        data = "#{id}.#{Time.now.to_i + expires_in}"
        data + "." + User.auth_token_mac(purpose, data, auth_token_binding(purpose))
      end

      def auth_token_binding(purpose)
        return email.to_s if purpose == "email_confirmation"
        return "nonce:" + magic_link_nonce.to_i.to_s if purpose == "magic_link"
        password_digest.to_s
      end

      def self.find_by_auth_token(purpose, token)
        parts = token.to_s.split(".")
        return nil unless parts.size == 3
        return nil if parts[1].to_i < Time.now.to_i
        user = find_by(id: parts[0].to_i)
        return nil if user.nil?
        data = parts[0].to_s + "." + parts[1].to_s
        Rusp.secure_compare(parts[2].to_s, auth_token_mac(purpose, data, user.auth_token_binding(purpose))) ? user : nil
      end

      def self.auth_token_mac(purpose, data, binding)
        Rusp.hmac_sha256_hex(Rusp.secret, purpose + "|" + data + "|" + binding)
      end

      private

      def normalize_email
        self.email = email.to_s.strip.downcase
      end

      def password_is_acceptable
        plain = @password_plain
        if plain.nil?
          errors.add(:password, "can't be blank") if password_digest.to_s.empty?
          return
        end
        errors.add(:password, "is too short (minimum is 8 characters)") if plain.length < 8
        conf = read_attribute("password_confirmation")
        errors.add(:password_confirmation, "doesn't match Password") if !conf.nil? && conf.to_s != plain
      end
    end
  RUBY

  AUTH_CONCERN = <<~'RUBY'
    # Included in ApplicationController by `rusp generate authentication`.
    #
    #   before_action :require_authentication            # signed in
    #   before_action :require_confirmed_email           # signed in, address confirmed
    #   current_user / authenticated?                    # actions and views
    module Authentication
      SESSION_COOKIE = "session_token"
      SESSION_TTL = 60 * 60 * 24 * 30       # a session row lives at most this long
      TWO_FACTOR_WINDOW = 5 * 60            # between the password and the code

      def current_session
        return @current_session if @current_session_loaded
        @current_session_loaded = true
        raw = cookies.signed_get(SESSION_COOKIE)
        # (decoded as binary; SQLite would compare a binary bind as a BLOB)
        token = raw.nil? ? "" : raw.dup.force_encoding(Encoding::UTF_8)
        s = token.empty? ? nil : Session.find_by(token: token)
        if s
          born = Rusp.to_utc_time(s.created_at)
          if born && Time.now.to_i - born.to_i > SESSION_TTL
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

      def require_confirmed_email
        return require_authentication unless authenticated?
        return if current_user.email_confirmed?
        redirect_to "/confirmations/new", alert: "Please confirm your email address first."
      end

      def after_authentication_url
        url = session[:return_to]
        session.delete(:return_to)
        url.nil? || url.empty? ? "/" : url
      end

      # remember: true keeps the browser signed in for SESSION_TTL; otherwise
      # the cookie ends with the browser session.
      def start_new_session_for(user, remember: false)
        s = Session.create(user_id: user.id, token: SecureRandom.urlsafe_base64(32),
                           ip_address: request.remote_ip, user_agent: request["user-agent"].to_s[0, 255])
        if remember
          cookies.signed_set(SESSION_COOKIE, s.token.to_s, httponly: true, same_site: "Lax", expires_in: SESSION_TTL,
                             secure: request.ssl?)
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
        User.find_by(id: id.to_i)
      end

      def clear_two_factor_challenge
        session.delete(:otp_user_id)
        session.delete(:otp_started_at)
        session.delete(:otp_remember)
      end

      # Absolute URL for mailed links: RUSP_HOST (set it in production, so a
      # forged Host header cannot redirect them), else this request's host.
      def auth_url(path)
        h = ENV["RUSP_HOST"].to_s
        return request.base_url + path if h.empty?
        (h.start_with?("http://") || h.start_with?("https://") ? h : "https://" + h) + path
      end

      def send_email_confirmation(user)
        AuthenticationMailer.new.email_confirmation(user, auth_url("/confirmations/#{user.email_confirmation_token}")).deliver_later
      end
    end
  RUBY

  AUTH_SESSIONS_CONTROLLER = <<~'RUBY'
    class SessionsController < ApplicationController
      rate_limit to: 10, within: 180, only: [:create]

      def new
      end

      def create
        user = User.find_by(email: params[:email].to_s.strip.downcase)
        if user ? user.authenticate(params[:password].to_s) : Rusp::BCrypt.dummy_verify(params[:password].to_s)
          remember = params[:remember_me].to_s == "1"
          if user.two_factor_enabled?
            start_two_factor_challenge(user, remember)
            redirect_to "/two_factor/challenge"
          else
            start_new_session_for(user, remember: remember)
            redirect_to after_authentication_url, notice: "Signed in."
          end
        else
          @error = "Try another email address or password."
          render :new, status: :unprocessable_entity
        end
      end

      def destroy
        terminate_session
        redirect_to "/sign_in", notice: "Signed out.", status: :see_other
      end
    end
  RUBY

  AUTH_REGISTRATIONS_CONTROLLER = <<~'RUBY'
    class RegistrationsController < ApplicationController
      rate_limit to: 10, within: 180, only: [:create]

      def new
        @user = User.new
      end

      def create
        @user = User.new(params.require(:user).permit(:email, :password, :password_confirmation))
        if @user.save
          send_email_confirmation(@user)
          start_new_session_for(@user)
          redirect_to "/", notice: "Welcome! We sent you a link to confirm your email address."
        else
          render :new, status: :unprocessable_entity
        end
      end
    end
  RUBY

  AUTH_PASSWORDS_CONTROLLER = <<~'RUBY'
    class PasswordsController < ApplicationController
      rate_limit to: 10, within: 180, only: [:create, :update]

      def new
      end

      def create
        user = User.find_by(email: params[:email].to_s.strip.downcase)
        if user
          AuthenticationMailer.new.password_reset(user, auth_url("/passwords/#{user.password_reset_token}/edit")).deliver_later
        end
        redirect_to "/sign_in", notice: "Password reset instructions sent (if a user with that email address exists)."
      end

      def edit
        @token = params[:token].to_s
        if User.find_by_password_reset_token(@token).nil?
          redirect_to "/passwords/new", alert: "Password reset link is invalid or has expired."
        end
      end

      def update
        @token = params[:token].to_s
        user = User.find_by_password_reset_token(@token)
        if user.nil?
          redirect_to "/passwords/new", alert: "Password reset link is invalid or has expired."
          return
        end
        before = user.password_digest.to_s
        user.password = params[:password].to_s
        user.write_attribute("password_confirmation", params[:password_confirmation].to_s)
        if !user.valid?
          @error = user.errors.full_messages.join(", ")
          render :edit, status: :unprocessable_entity
        elsif !user.reset_password_digest!(before)
          # a concurrent request used this link first
          redirect_to "/passwords/new", alert: "Password reset link is invalid or has expired."
        else
          user.confirm_email! # the link proved the address
          user.sessions.destroy_all # signed out everywhere
          redirect_to "/sign_in", notice: "Password has been reset.", status: :see_other
        end
      end
    end
  RUBY

  AUTH_MAGIC_LINKS_CONTROLLER = <<~'RUBY'
    # Passwordless sign-in (magic links): a link mailed to the
    # address signs in once, within 15 minutes. Opening it shows a button
    # (a POST): mail scanners that fetch links do not use it up.
    class MagicLinksController < ApplicationController
      rate_limit to: 10, within: 180, only: [:create, :consume]

      def new
      end

      def create
        user = User.find_by(email: params[:email].to_s.strip.downcase)
        if user
          AuthenticationMailer.new.magic_link(user, auth_url("/magic_links/#{user.magic_link_token}")).deliver_later
        end
        redirect_to "/sign_in", notice: "We sent you a sign-in link (if a user with that email address exists)."
      end

      def show
        @token = params[:token].to_s
        if User.find_by_magic_link_token(@token).nil?
          redirect_to "/magic_links/new", alert: "That sign-in link is invalid, used or expired."
        end
      end

      def consume
        user = User.find_by_magic_link_token(params[:token].to_s)
        if user.nil? || !user.consume_magic_link!(user.magic_link_nonce.to_i)
          redirect_to "/magic_links/new", alert: "That sign-in link is invalid, used or expired."
          return
        end
        user.confirm_email! # the link proved the address
        if user.two_factor_enabled?
          start_two_factor_challenge(user, false)
          redirect_to "/two_factor/challenge"
        else
          start_new_session_for(user)
          redirect_to after_authentication_url, notice: "Signed in."
        end
      end
    end
  RUBY

  AUTH_CONFIRMATIONS_CONTROLLER = <<~'RUBY'
    # Email confirmation: the link mailed at sign
    # up, a page to ask for another, and `require_confirmed_email` (in
    # concerns/authentication.rb) to keep unconfirmed users out of a page.
    class ConfirmationsController < ApplicationController
      before_action :require_authentication, only: [:new, :create]
      rate_limit to: 5, within: 600, only: [:create]

      def new
      end

      def create
        if current_user.email_confirmed?
          redirect_to "/", notice: "Your email address is already confirmed."
        else
          send_email_confirmation(current_user)
          redirect_to "/confirmations/new", notice: "We sent you a new confirmation link."
        end
      end

      def show
        user = User.find_by_email_confirmation_token(params[:token].to_s)
        if user.nil?
          redirect_to "/", alert: "That confirmation link is invalid or has expired."
        else
          user.confirm_email!
          redirect_to "/", notice: "Thanks! Your email address is confirmed."
        end
      end
    end
  RUBY

  AUTH_TWO_FACTOR_CONTROLLER = <<~'RUBY'
    # Two-factor sign-in with an authenticator app (TOTP, RFC 6238) and
    # single-use recovery codes.
    #
    #   GET    /two_factor               set up (secret + otpauth link) or manage
    #   POST   /two_factor               turn on: the first code proves the app has the secret
    #   DELETE /two_factor               turn off (asks for the password)
    #   POST   /two_factor/recovery_codes  new recovery codes
    #   GET    /two_factor/challenge     after the password, at sign in
    #   POST   /two_factor/challenge     the code (or a recovery code)
    class TwoFactorController < ApplicationController
      ISSUER = "Rusp"
      before_action :require_authentication, except: [:challenge, :verify]
      rate_limit to: 10, within: 180, only: [:create, :verify, :destroy]

      def show
        @user = current_user
        unless @user.two_factor_enabled?
          if @user.otp_secret.to_s.empty?
            @user.update_column(:otp_secret, Rusp::TOTP.random_secret)
            @user.reload
          end
          @secret = @user.otp_secret.to_s
          @uri = Rusp::TOTP.provisioning_uri(@secret, @user.email.to_s, issuer: ISSUER)
          @qr = Rusp::QRCode.svg(@uri)
        end
        @remaining = Rusp::TOTP.remaining_codes(@user.otp_recovery_codes.to_s)
      end

      def create
        user = current_user
        step = Rusp::TOTP.verify(user.otp_secret.to_s, params[:code].to_s)
        if step.nil?
          redirect_to "/two_factor", alert: "That code didn't match. Check your authenticator app's clock and try again."
          return
        end
        @codes = Rusp::TOTP.recovery_codes
        user.update_columns(otp_required: true, otp_last_step: step, otp_recovery_codes: Rusp::TOTP.digest_codes(@codes))
        flash.now[:notice] = "Two-factor sign-in is on."
        render :recovery_codes
      end

      def regenerate
        user = current_user
        unless user.two_factor_enabled?
          redirect_to "/two_factor"
          return
        end
        @codes = Rusp::TOTP.recovery_codes
        user.update_column(:otp_recovery_codes, Rusp::TOTP.digest_codes(@codes))
        render :recovery_codes
      end

      def destroy
        user = current_user
        if user.authenticate(params[:password].to_s)
          user.update_columns(otp_required: false, otp_secret: nil, otp_last_step: 0, otp_recovery_codes: nil)
          redirect_to "/two_factor", notice: "Two-factor sign-in is off.", status: :see_other
        else
          redirect_to "/two_factor", alert: "Wrong password.", status: :see_other
        end
      end

      def challenge
        redirect_to "/sign_in", alert: "Please sign in first." if two_factor_pending_user.nil?
      end

      def verify
        user = two_factor_pending_user
        if user.nil?
          redirect_to "/sign_in", alert: "Please sign in again."
          return
        end
        # Per account, whatever the address: the per-IP rate limit alone let
        # a botnet holding the password walk the million codes.
        if Rusp.throttled?("two_factor:#{user.id}", 10, 900)
          clear_two_factor_challenge
          redirect_to "/sign_in", alert: "Too many attempts. Try signing in again later."
          return
        end
        code = params[:code].to_s.strip
        ok = false
        step = Rusp::TOTP.verify(user.otp_secret.to_s, code, after: user.otp_last_step.to_i)
        if step && user.consume_otp_step!(step)
          ok = true
        elsif step.nil?
          before = user.otp_recovery_codes.to_s
          rest = Rusp::TOTP.use_recovery_code(before, code)
          ok = true if rest && user.consume_recovery_codes!(before, rest)
        end
        if ok
          remember = session[:otp_remember].to_s == "1"
          clear_two_factor_challenge
          start_new_session_for(user, remember: remember)
          redirect_to after_authentication_url, notice: "Signed in."
        else
          @error = "That code didn't work."
          render :challenge, status: :unprocessable_entity
        end
      end
    end
  RUBY

  AUTH_MAILER = <<~'RUBY'
    class AuthenticationMailer < Rusp::Mailer
      default from: "noreply@example.com"

      def password_reset(user, url)
        mail to: user.email, subject: "Reset your password",
             body: "You can reset your password within the next 15 minutes on this page:\n\n#{url}\n\n" \
                   "If you didn't request a password reset, you can ignore this message."
      end

      def magic_link(user, url)
        mail to: user.email, subject: "Your sign-in link",
             body: "Open this link within 15 minutes to sign in:\n\n#{url}\n\n" \
                   "If you didn't ask for it, you can ignore this message."
      end

      def email_confirmation(user, url)
        mail to: user.email, subject: "Confirm your email address",
             body: "Welcome! Please confirm your email address by opening this link (valid for 3 days):\n\n#{url}\n\n" \
                   "If you didn't sign up, you can ignore this message."
      end
    end
  RUBY

  AUTH_VIEW_SIGN_IN = <<~'ERB'
    <h1>Sign in</h1>
    <% if @error %><p class="alert"><%= @error %></p><% end %>
    <%= form_with url: "/sign_in" do |f| %>
      <div class="field"><%= f.label :email, "Email address" %><%= f.email_field :email, required: "required", autofocus: "autofocus", autocomplete: "username" %></div>
      <div class="field"><%= f.label :password %><%= f.password_field :password, required: "required", autocomplete: "current-password" %></div>
      <div class="field"><label><%= f.check_box :remember_me %> Remember me</label></div>
      <div class="actions"><%= f.submit "Sign in" %></div>
    <% end %>
    <p><%= link_to "Sign up", "/sign_up" %> · <%= link_to "Forgot password?", "/passwords/new" %> · <%= link_to "Email me a sign-in link", "/magic_links/new" %></p>
  ERB

  AUTH_VIEW_MAGIC_LINK_NEW = <<~'ERB'
    <h1>Sign in with a link</h1>
    <%= form_with url: "/magic_links" do |f| %>
      <div class="field"><%= f.label :email, "Email address" %><%= f.email_field :email, required: "required", autocomplete: "username" %></div>
      <div class="actions"><%= f.submit "Email me a sign-in link" %></div>
    <% end %>
  ERB

  AUTH_VIEW_MAGIC_LINK_SHOW = <<~'ERB'
    <h1>Sign in</h1>
    <%= form_with url: "/magic_links/" + @token do |f| %>
      <div class="actions"><%= f.submit "Sign in" %></div>
    <% end %>
  ERB

  AUTH_VIEW_SIGN_UP = <<~'ERB'
    <h1>Sign up</h1>
    <%= form_with model: @user, url: "/sign_up", method: :post do |f| %>
      <%= f.errors %>
      <div class="field"><%= f.label :email, "Email address" %><%= f.email_field :email, required: "required", autocomplete: "username" %></div>
      <div class="field"><%= f.label :password %><%= f.password_field :password, required: "required", autocomplete: "new-password" %></div>
      <div class="field"><%= f.label :password_confirmation %><%= f.password_field :password_confirmation, required: "required", autocomplete: "new-password" %></div>
      <div class="actions"><%= f.submit "Sign up" %></div>
    <% end %>
    <p><%= link_to "Sign in", "/sign_in" %></p>
  ERB

  AUTH_VIEW_PASSWORD_NEW = <<~'ERB'
    <h1>Forgot your password?</h1>
    <%= form_with url: "/passwords" do |f| %>
      <div class="field"><%= f.label :email, "Email address" %><%= f.email_field :email, required: "required" %></div>
      <div class="actions"><%= f.submit "Email reset instructions" %></div>
    <% end %>
  ERB

  AUTH_VIEW_PASSWORD_EDIT = <<~'ERB'
    <h1>Update your password</h1>
    <% if @error %><p class="alert"><%= @error %></p><% end %>
    <%= form_with url: "/passwords/" + @token, method: :patch do |f| %>
      <div class="field"><%= f.label :password, "New password" %><%= f.password_field :password, required: "required", autocomplete: "new-password" %></div>
      <div class="field"><%= f.label :password_confirmation, "Repeat new password" %><%= f.password_field :password_confirmation, required: "required", autocomplete: "new-password" %></div>
      <div class="actions"><%= f.submit "Save" %></div>
    <% end %>
  ERB

  AUTH_VIEW_CONFIRMATION_NEW = <<~'ERB'
    <h1>Confirm your email address</h1>
    <p>We sent a confirmation link to <strong><%= current_user.email %></strong>. Open it to continue.</p>
    <%= button_to "Send the link again", "/confirmations" %>
  ERB

  AUTH_VIEW_TWO_FACTOR_SHOW = <<~'ERB'
    <h1>Two-factor sign-in</h1>
    <% if @user.two_factor_enabled? %>
      <p>Two-factor sign-in is <strong>on</strong>. You have <%= pluralize(@remaining, "recovery code") %> left.</p>
      <%= button_to "Make new recovery codes", "/two_factor/recovery_codes" %>
      <h2>Turn it off</h2>
      <%= form_with url: "/two_factor", method: :delete do |f| %>
        <div class="field"><%= f.label :password, "Your password" %><%= f.password_field :password, required: "required", autocomplete: "current-password" %></div>
        <div class="actions"><%= f.submit "Turn off two-factor sign-in" %></div>
      <% end %>
    <% else %>
      <p>Scan this code with an authenticator app (1Password, Google Authenticator, Authy...),
         or enter the key by hand, then type the 6-digit code it shows.</p>
      <div class="qr"><%== @qr %></div>
      <p>Key: <code id="otp-secret"><%= @secret %></code></p>
      <p><a href="<%= @uri %>">Open in an authenticator app</a></p>
      <%= form_with url: "/two_factor" do |f| %>
        <div class="field"><%= f.label :code, "Code" %><%= f.text_field :code, required: "required", autocomplete: "one-time-code", inputmode: "numeric" %></div>
        <div class="actions"><%= f.submit "Turn on two-factor sign-in" %></div>
      <% end %>
    <% end %>
  ERB

  AUTH_VIEW_RECOVERY_CODES = <<~'ERB'
    <h1>Recovery codes</h1>
    <p>Keep these somewhere safe. Each one signs you in once if you lose your authenticator app.
       They are shown only now.</p>
    <ul class="recovery-codes">
      <% @codes.each do |c| %><li><code><%= c %></code></li><% end %>
    </ul>
    <p><%= link_to "Done", "/two_factor" %></p>
  ERB

  AUTH_VIEW_CHALLENGE = <<~'ERB'
    <h1>Two-factor sign-in</h1>
    <% if @error %><p class="alert"><%= @error %></p><% end %>
    <p>Enter the code from your authenticator app, or one of your recovery codes.</p>
    <%= form_with url: "/two_factor/challenge" do |f| %>
      <div class="field"><%= f.label :code, "Code" %><%= f.text_field :code, required: "required", autofocus: "autofocus", autocomplete: "one-time-code" %></div>
      <div class="actions"><%= f.submit "Verify" %></div>
    <% end %>
  ERB

  AUTH_TEST = <<~'RUBY'
    class AuthenticationTest < Rusp::IntegrationTest
      def sign_up(email = "ada@example.com")
        post "/sign_up", params: { user: { email: email, password: "password123", password_confirmation: "password123" } }
      end

      def test_sign_up_sends_a_confirmation_link
        sign_up
        assert_redirected_to "/"
        assert_equal 1, User.count
        refute User.first.email_confirmed?
        perform_enqueued_jobs
        assert_equal 1, deliveries.size
        assert_includes deliveries.last.subject, "Confirm"
      end

      def test_sign_in_with_a_wrong_password_fails
        sign_up
        reset!
        post "/sign_in", params: { email: "ada@example.com", password: "nope" }
        assert_response 422
      end

      def test_sign_in_and_out
        sign_up
        reset!
        post "/sign_in", params: { email: "ada@example.com", password: "password123", remember_me: "1" }
        assert_redirected_to "/"
        delete "/sign_out"
        assert_redirected_to "/sign_in"
      end
    end
  RUBY

  # rusp generate oauth github [google gitlab microsoft NAME...]
  def self.gen_oauth(providers)
    need_app!
    mounted = File.exist?("config/routes.rb") && File.read("config/routes.rb").match?(/^\s*mount\s+Rusp::Auth\b/)
    die("run `rusp generate authentication` first (oauth signs users in through it)") unless mounted || File.exist?("app/controllers/concerns/authentication.rb")
    die("usage: rusp generate oauth PROVIDER... (github google gitlab microsoft, or any name)") if providers.empty?
    unless File.exist?("app/models/identity.rb")
      write_migration(migration_version, "create_identities", <<~RUBY)
        create_table :identities do |t|
          t.references :user
          t.string :provider, null: false
          t.string :uid, null: false
          t.string :email
          t.timestamps
        end
        add_index :identities, [:provider, :uid], unique: true
      RUBY
      write("app/models/identity.rb", <<~'RUBY')
        # An account at an OAuth provider ("github", uid) linked to a user.
        class Identity < ApplicationRecord
          belongs_to :user
        end
      RUBY
      if File.exist?("app/models/user.rb")
        src = File.read("app/models/user.rb")
        unless src.include?("has_many :identities")
          src = src.sub(/^(\s*)has_many :sessions.*\n/) { |m| m + m[/\A\s*/].to_s + "has_many :identities, dependent: :destroy\n" }
          src = src.sub(/^  auth\b.*\n/) { |m| m + "  has_many :identities, dependent: :destroy\n" } unless src.include?("has_many :identities") # (the `auth` line)
          File.write("app/models/user.rb", src)
          status("update", "app/models/user.rb (has_many :identities)")
        end
      end
      write("app/controllers/oauth_controller.rb", OAUTH_CONTROLLER)
      add_route("  get \"/auth/:provider\", to: \"oauth#start\", as: \"oauth\"\n" \
                "  get \"/auth/:provider/callback\", to: \"oauth#callback\"\n")
      view = "app/views/sessions/new.html.erb"
      if mounted && !File.exist?(view)
        # the engine's sign-in page, in the app, with the buttons (app/views/auth/sessions/new.html.erb replaces the gem's)
        view = "app/views/auth/sessions/new.html.erb"
        gen_auth_views(["sessions"]) unless File.exist?(view)
      end
      if File.exist?(view) && !File.read(view).include?("Rusp::OAuth")
        File.write(view, File.read(view) + OAUTH_BUTTONS)
        status("update", "#{view} (sign-in buttons)")
      end
    end
    # the providers go in config/initializers/auth.rb (those an older app keeps in config/application.rb still count)
    init = AUTH_CONFIG
    cfg = File.exist?(init) ? File.read(init) : "# Authentication settings (docs/modules.md#authentication in Rusp).\n"
    older = File.exist?(app_config_file) ? File.read(app_config_file) : ""
    providers.each do |pr|
      name = underscore(pr)
      next if cfg.include?("Rusp::OAuth.provider :#{name},") || older.include?("Rusp::OAuth.provider :#{name},")
      up = name.upcase
      cfg << "\n# Sign in with #{camelize(name)} (rusp generate oauth): register the app at the provider with the\n" \
             "# callback URL https://YOUR-HOST/auth/#{name}/callback, then set #{up}_CLIENT_ID / #{up}_CLIENT_SECRET.\n" \
             "Rusp::OAuth.provider :#{name}, client_id: ENV[\"#{up}_CLIENT_ID\"].to_s, client_secret: ENV[\"#{up}_CLIENT_SECRET\"].to_s"
      cfg << (%w[github google gitlab microsoft].include?(name) ? "\n" :
              ",\n  authorize_url: \"https://#{name}.example/oauth/authorize\", token_url: \"https://#{name}.example/oauth/token\",\n" \
              "  userinfo_url: \"https://#{name}.example/oauth/userinfo\"\n")
      status(File.exist?(init) ? "update" : "create", "#{init} (Rusp::OAuth.provider :#{name})")
    end
    mkdir_p(File.dirname(init))
    File.write(init, cfg)
    say "\nOAuth sign-in added: /auth/<provider> and /auth/<provider>/callback. Run `rusp build`."
  end

  OAUTH_CONTROLLER = <<~'RUBY'
    # "Sign in with ..." (rusp generate oauth). The provider's account is an
    # Identity of a user: found again on the next sign-in, linked to the
    # signed-in user, or to the user with the same address when the
    # provider says the address is verified, or a new user.
    class OauthController < ApplicationController
      rate_limit to: 20, within: 180, only: [:callback]

      def start
        provider = params[:provider].to_s
        if Rusp::OAuth.find(provider).nil?
          redirect_to "/sign_in", alert: "Unknown sign-in provider."
          return
        end
        redirect_to oauth_authorize_url(provider, auth_url("/auth/#{provider}/callback")), allow_other_host: true
      end

      def callback
        provider = params[:provider].to_s
        prov = Rusp::OAuth.find(provider)
        if prov.nil?
          redirect_to "/sign_in", alert: "Unknown sign-in provider."
          return
        end
        profile = nil
        begin
          profile = oauth_profile(provider, auth_url("/auth/#{provider}/callback"))
        rescue Rusp::OAuth::Error => e
          redirect_to "/sign_in", alert: e.message
          return
        rescue Rusp::HTTP::Error => e
          redirect_to "/sign_in", alert: "#{prov.label} could not be reached (#{e.message})."
          return
        end
        identity = Identity.find_by(provider: provider, uid: profile.uid)
        user = identity.nil? ? nil : User.find_by(id: identity.user_id)
        if authenticated?
          if user && user.id != current_user.id
            redirect_to "/", alert: "That #{prov.label} account is linked to another user."
            return
          end
          Identity.create!(user_id: current_user.id, provider: provider, uid: profile.uid, email: profile.email) if user.nil?
          redirect_to "/", notice: "#{prov.label} account linked."
          return
        end
        if user.nil?
          user = User.find_by(email: profile.email) if profile.email_verified && !profile.email.empty?
          if user && !user.email_confirmed?
            # The provider proved the address; the account holding it never
            # did. Whoever made it (perhaps not the address's owner, waiting
            # for this) loses its password, sessions and two-factor setup.
            user.password = SecureRandom.urlsafe_base64(24)
            user.save
            user.update_columns(otp_required: false, otp_secret: nil, otp_last_step: 0, otp_recovery_codes: nil)
            user.sessions.destroy_all
            user.confirm_email!
          end
          if user.nil?
            if profile.email.empty?
              redirect_to "/sign_in", alert: "#{prov.label} did not share an email address."
              return
            end
            user = User.new(email: profile.email, password: SecureRandom.urlsafe_base64(24))
            unless user.save
              redirect_to "/sign_in", alert: "Could not sign up with #{prov.label}: #{user.errors.full_messages.join(", ")}."
              return
            end
            if profile.email_verified
              user.confirm_email!
            else
              send_email_confirmation(user)
            end
          end
          Identity.create!(user_id: user.id, provider: provider, uid: profile.uid, email: profile.email)
        end
        if user.two_factor_enabled?
          start_two_factor_challenge(user, false)
          redirect_to "/two_factor/challenge"
          return
        end
        start_new_session_for(user)
        redirect_to after_authentication_url, notice: "Signed in with #{prov.label}."
      end
    end
  RUBY

  OAUTH_BUTTONS = <<~'ERB'
    <div class="oauth">
      <% Rusp::OAuth.providers.each do |p| %>
        <p><%= link_to "Sign in with " + p.label, "/auth/" + p.name, class: "button" %></p>
      <% end %>
    </div>
  ERB
end

# ---- the mounted engine: `mount Rusp::Auth => "/"` (gems/rusp_auth/auth.rb) ----
module RuspCLI
  # Where `rusp build` puts the engine's app files the app does not replace
  # (an app folder of the build: cli/rusp.rb's engine roots).
  AUTH_ENGINE = "build/rusp_auth/app"
  # [feature's controller file, class]: Rusp::Auth::<class> is the gem's;
  # <class> itself is the app's app/controllers/<file>_controller.rb, else
  # an empty subclass the build writes.
  AUTH_CONTROLLERS = [["sessions", "SessionsController"], ["registrations", "RegistrationsController"],
                      ["passwords", "PasswordsController"], ["confirmations", "ConfirmationsController"],
                      ["two_factor", "TwoFactorController"], ["magic_links", "MagicLinksController"]]
  # `rusp generate auth:views NAME...`: the features' view folders.
  AUTH_VIEW_FEATURES = %w[sessions registrations passwords confirmations two_factor magic_links]

  ($rusp_cli_tools ||= [[""]].first(0)) << ["Rusp::Auth", "auth", "rusp_auth", ->(mode, _dev, uses_db) { uses_db && mode != "runner" }, "auth_requires", ""] # (test builds too: the app's tests sign in)
  ($rusp_cli_model_macros ||= [["", ""]].first(0)) << ["^  auth[ \\t]*(#.*)?$", "auth_model_macro"]
  ($rusp_cli_engines ||= [["", ""]].first(0)) << ["auth", "auth_engine_prepare"]
  ($rusp_cli_user_providers ||= [""].first(0)) << "auth"

  # auth.rb with the mount, or for a model's `auth` line (whose gem the Gemfile must name).
  #: (String, Array[String]) -> void
  def self.auth_requires(m, tools)
    return unless tools.include?("auth") || auth_macro_used?
    auth_gem_file("auth", "a model's `auth` line") unless tools.include?("auth")
    m << tool_gem_require("rusp_auth", "auth")
    nil
  end

  # A model's `auth` line: the lines of gems/rusp_auth/user_macro.rb in its
  # place; the model's has_secure_password becomes Rusp::SecurePassword,
  # whose password handling those lines build on.
  #: (String) -> String
  def self.auth_model_macro(src)
    body = File.read(tool_gem_file("rusp_auth", "user_macro.rb")).lines.reject { |l| l.start_with?("#") }
    while !body.empty? && body[0].strip.empty?
      body.shift
    end
    out = +""
    src.each_line do |line|
      if line.match?(/\A  auth[ \t]*(#.*)?$/)
        body.each { |b| out << (b.strip.empty? ? "\n" : "  " + b) }
      elsif line.match?(/\A  has_secure_password[ \t]*(#.*)?$/)
        out << "  include Rusp::SecurePassword\n"
      else
        out << line
      end
    end
    out
  end

  # Does a model say `auth`? (Then gems/rusp_auth/auth.rb is loaded, even in the db: tasks.)
  #: () -> bool
  def self.auth_macro_used?
    app_glob("app/models/**/*.rb").any? { |f| File.read(f).match?(/^  auth[ \t]*(#.*)?$/) }
  end

  # Before a build: the engine's app files into AUTH_ENGINE when the routes
  # mount Rusp::Auth (the app's file of the same path wins), an empty
  # subclass per controller the app does not define, and the include of
  # Rusp::Auth::Controller in ApplicationController. Without the mount
  # (or in the db: tasks) AUTH_ENGINE goes: nothing of it stays in build/.
  #: (bool) -> void
  def self.auth_engine_prepare(on)
    $rusp_cli_engine_roots << AUTH_ENGINE unless $rusp_cli_engine_roots.include?(AUTH_ENGINE)
    auth_rm_tree("build/rusp_auth")
    return unless on
    src = File.join(tool_gem_dir("rusp_auth"), "app")
    first = [""].first(0)
    Dir.glob(File.join(src, "**/*")).sort.each do |f|
      next unless File.file?(f)
      rel = f.delete_prefix(src + "/")
      next if File.exist?(File.join("app", rel)) # the app's own file of the same name
      c = AUTH_CONTROLLERS.find { |x| rel == "controllers/rusp/auth/#{x[0]}_controller.rb" }
      if !c.nil? && !File.exist?("app/controllers/#{c[0]}_controller.rb")
        # no controller of the app's own: the gem's is the route's controller
        # itself (SessionsController), one class, no subclass layer
        dest = File.join(AUTH_ENGINE, "controllers/#{c[0]}_controller.rb")
        text = File.read(f).sub("class Rusp::Auth::#{c[1]} < ApplicationController", "class #{c[1]} < ApplicationController")
        mkdir_p(File.dirname(dest))
        File.write(dest, "# Generated by `rusp build` (mount Rusp::Auth) from the gem's Rusp::Auth::#{c[1]}: app/controllers/#{c[0]}_controller.rb replaces it.\n" + text)
        next
      end
      dest = File.join(AUTH_ENGINE, rel)
      mkdir_p(File.dirname(dest))
      File.binwrite(dest, File.binread(f))
      first << dest if rel.start_with?("controllers/rusp/auth/") # (the app's controller subclasses it: loaded first)
    end
    app_ctrl = File.exist?("app/controllers/application_controller.rb") ? File.read("app/controllers/application_controller.rb") : ""
    unless app_ctrl.match?(/^\s*include\s+Authentication\b/) # (an app with its own authentication concern keeps it)
      inc = File.join(AUTH_ENGINE, "controllers/rusp/auth/auth_controller.rb")
      mkdir_p(File.dirname(inc))
      File.write(inc, "# Generated by `rusp build` (mount Rusp::Auth): current_user and the sign-in hooks in every controller.\n" \
                      "class ApplicationController\n  include Rusp::Auth::Controller\nend\n")
      first.unshift(inc)
    end
    first.each { |f| $rusp_cli_engine_first << f }
  end

# Deletes a folder of build/ and everything in it (the CLI loads no FileUtils).
#: (String) -> void
def self.auth_rm_tree(dir)
  return unless File.directory?(dir)
  Dir.glob(File.join(dir, "**", "*"), File::FNM_DOTMATCH).sort_by { |f| -f.length }.each do |f|
    next if File.basename(f) == "." || File.basename(f) == ".."
    File.directory?(f) ? Dir.rmdir(f) : File.delete(f)
  end
  Dir.rmdir(dir)
end

  # `rusp new` (and `rusp generate authentication`): users and
  # sessions, the User model's two lines, the mount line, the settings
  # initializer and the tests. The controllers and views stay the gem's.
  def self.gen_authentication_mount
    need_app!
    if File.exist?("app/models/user.rb")
      say "        skip  app/models/user.rb (exists)"
    else
      write_migration(migration_version, "create_users", AUTH_USERS_TABLE)
      write("app/models/user.rb", "class User < ApplicationRecord\n  has_secure_password\n  auth # sign-in, confirmation, two-factor and magic-link tokens (gem rusp_auth)\nend\n")
    end
    if (sessions = Dir.glob("db/migrate/*_create_sessions.rb").first)
      say "        skip  #{sessions} (exists)"
    else
      write_migration(migration_version, "create_sessions", AUTH_SESSIONS_TABLE)
    end
    write("app/models/session.rb", "# A signed-in browser. The cookie holds a signed random token; deleting\n# the row signs that browser out.\nclass Session < ApplicationRecord\n  belongs_to :user\nend\n") unless File.exist?("app/models/session.rb")
    write(AUTH_CONFIG, AUTH_INITIALIZER) unless File.exist?(AUTH_CONFIG)
    write("test/integration/authentication_test.rb", AUTH_TEST) if (Dir.exist?("test") || $rusp_auth_quiet) && !File.exist?("test/integration/authentication_test.rb")
    routes = File.exist?("config/routes.rb") ? File.read("config/routes.rb") : ""
    add_route("  mount Rusp::Auth => \"/\"\n") unless routes.match?(/^\s*mount\s+Rusp::Auth\b/)
    return if $rusp_auth_quiet
    say "\nAuthentication added: `mount Rusp::Auth => \"/\"` in config/routes.rb (sign up, sign in, password reset,\n" \
        "email confirmation, two-factor sign-in, magic links). Settings: #{AUTH_CONFIG}. Change a page with\n" \
        "`rusp generate auth:views`, a controller with `rusp generate auth:controllers`. Run `rusp build`."
  end

  AUTH_USERS_TABLE = <<~RUBY
    create_table :users do |t|
      t.string :email, null: false
      t.string :password_digest, null: false
      t.datetime :email_confirmed_at
      t.string :otp_secret
      t.boolean :otp_required, null: false, default: false
      t.integer :otp_last_step, null: false, default: 0
      t.text :otp_recovery_codes
      t.integer :magic_link_nonce, null: false, default: 0
      t.boolean :admin, null: false, default: false
      t.timestamps
    end
    add_index :users, :email, unique: true
  RUBY

  AUTH_SESSIONS_TABLE = <<~RUBY
    create_table :sessions do |t|
      t.references :user
      t.string :token, null: false
      t.string :ip_address
      t.string :user_agent
      t.timestamps
    end
    add_index :sessions, :token, unique: true
  RUBY

  AUTH_INITIALIZER = <<~'RUBY'
    # Authentication settings (gem rusp_auth, docs/modules.md#customize-auth in Rusp).
    # The routes are `mount Rusp::Auth => "/"` in config/routes.rb; `only:` there
    # leaves features out the same way.
    Rusp::Auth.setup do |c|
      # c.sign_up = false               # no sign-up page (invite users yourself)
      # c.two_factor = false            # no /two_factor, no code at sign-in
      # c.magic_links = false           # no sign-in links by mail
      # c.confirmations = false         # no confirmation mail at sign-up
      # c.password_length = 12..128
      # c.sign_in_after_reset = true    # a password reset signs the user in
      # c.session_ttl = 14 * 24 * 3600  # how long "remember me" lasts (seconds)
    end
  RUBY

  # `rusp generate auth:views [FEATURE...]`: the gem's views into
  # app/views/auth/<feature>/ (all of them, or the features named:
  # sessions registrations passwords confirmations two_factor magic_links).
  # Only the files written replace the gem's.
  #: (Array[String]) -> void
  def self.gen_auth_views(features)
    need_app!
    want = features.empty? ? AUTH_VIEW_FEATURES : features
    bad = want - AUTH_VIEW_FEATURES
    die("rusp generate auth:views: no such feature #{bad.join(", ")} (#{AUTH_VIEW_FEATURES.join(", ")})") unless bad.empty?
    src = File.join(tool_gem_dir("rusp_auth"), "app/views/auth")
    want.each do |f|
      Dir.glob(File.join(src, f, "*")).sort.each { |v| write(File.join("app/views/auth", f, File.basename(v)), File.read(v)) }
    end
  end

  # `rusp generate auth:controllers [FEATURE...]`: app/controllers/<feature>_controller.rb,
  # each a subclass of the gem's with its actions calling super (the usual
  # pattern). Only the files written replace the gem's.
  #: (Array[String]) -> void
  def self.gen_auth_controllers(features)
    need_app!
    names = AUTH_CONTROLLERS.map { |c| c[0] }
    want = features.empty? ? names : features
    bad = want - names
    die("rusp generate auth:controllers: no such feature #{bad.join(", ")} (#{names.join(", ")})") unless bad.empty?
    src = File.join(tool_gem_dir("rusp_auth"), "app/controllers/rusp/auth")
    AUTH_CONTROLLERS.each do |c|
      next unless want.include?(c[0])
      actions = File.read(File.join(src, "#{c[0]}_controller.rb")).scan(/^  def (\w+)\s*$/).map { |x| x[0].to_s }
      body = +"# Rusp's #{c[0]} (gem rusp_auth), changed here: each action calls the gem's with `super`.\n"
      body << "class #{c[1]} < Rusp::Auth::#{c[1]}\n"
      body << actions.map { |a| "  # def #{a}\n  #   super\n  # end\n" }.join("\n")
      body << "end\n"
      write("app/controllers/#{c[0]}_controller.rb", body)
    end
  end
end
