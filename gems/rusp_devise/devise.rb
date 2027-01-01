# Devise's API over Rusp (integration.rusp): the configuration, the
# model macro, the routes, the controller helpers. The controllers, views
# and mailer are in app/ (an app folder of the build when the Gemfile names
# gem "devise").
#
# One resource scope, :user, as almost every app has (current_user,
# user_signed_in?, authenticate_user!, user_session); the model is the
# class `devise_for :users` names (class_name:, else User).
#
# Passwords are bcrypt digests in the encrypted_password column, the
# format Devise writes, so the users of an existing database sign in as
# before. The session keeps the user's id; `remember_me` a signed cookie.
module Devise
  # Devise.setup's settings (config/initializers/devise.rb). Those Rusp
  # has no use for are kept and ignored.
  class Responder
    attr_accessor :error_status, :redirect_status

    def initialize
      @error_status = :unprocessable_entity
      @redirect_status = :see_other
    end
  end

  class Config
    attr_accessor :mailer_sender, :mailer, :parent_mailer, :parent_controller, :case_insensitive_keys, :strip_whitespace_keys,
                  :skip_session_storage, :stretches, :pepper, :reconfirmable, :expire_all_remember_me_on_sign_out,
                  :password_length, :email_regexp, :reset_password_within, :sign_out_via, :scoped_views,
                  :sign_in_after_reset_password, :sign_in_after_change_password, :secret_key, :rememberable_options,
                  :remember_for, :extend_remember_period, :navigational_formats, :timeout_in, :lock_strategy,
                  :unlock_strategy, :unlock_keys, :maximum_attempts, :unlock_in, :last_attempt_warning, :confirm_within,
                  :allow_unconfirmed_access_for, :confirmation_keys, :paranoid, :send_password_change_notification,
                  :send_email_changed_notification, :authentication_keys, :request_keys, :params_authenticatable,
                  :http_authenticatable, :http_authenticatable_on_xhr, :http_authentication_realm, :clean_up_csrf_token_on_authentication,
                  :reset_password_keys, :sign_in_after_confirm, :token_generator, :router_name, :omniauth_path_prefix,
                  :timeout_in_seconds, :responder

    def initialize
      @mailer_sender = "please-change-me-at-config-initializers-devise@example.com"
      @case_insensitive_keys = [:email]
      @strip_whitespace_keys = [:email]
      @password_length = 6..128
      @email_regexp = /\A[^@\s]+@[^@\s]+\z/
      @reset_password_within = 21_600
      @remember_for = 1_209_600
      @sign_out_via = :delete
      @sign_in_after_reset_password = true
      @paranoid = false
      @responder = Responder.new
      @omniauth = [[""]].first(0)
    end

    # config.omniauth :github, id, secret, scope: "..." (recorded; Rusp's
    # OAuth is Rusp::OAuth)
    def omniauth(provider, *args, **opts)
      @omniauth << [provider.to_s]
      nil
    end

    # config.warden { |manager| ... } and config.jwt { ... }: nothing to set up
    def warden; nil; end
    def jwt; nil; end
  end

  CONFIG = Config.new

  def self.setup
    yield CONFIG
  end

  # Devise::Encryptor.digest(User, "password") (test fixtures write it)
  module Encryptor
    def self.digest(_klass, password)
      Rusp::BCrypt.create(password.to_s)
    end

    def self.compare(_klass, hashed, password)
      !hashed.to_s.empty? && Rusp::BCrypt.verify_digest(password.to_s, hashed.to_s)
    end
  end

  def self.email_regexp; CONFIG.email_regexp; end
  def self.password_length; CONFIG.password_length; end
  def self.mailer_sender; CONFIG.mailer_sender.to_s; end

  # ---- mappings: devise_for :users -> "user" -> User ------------------------------

  $rusp_devise_mappings = [["", ""]].first(0) # [scope, class name]
  $rusp_devise_modules = { "" => [""] }       # class name -> its modules
  $rusp_devise_modules.delete("")

  def self.add_mapping(scope, class_name)
    $rusp_devise_mappings << [scope, class_name] unless $rusp_devise_mappings.any? { |m| m[0] == scope }
    nil
  end

  # The default scope ("user") and its model's name.
  def self.default_scope
    $rusp_devise_mappings.empty? ? "user" : $rusp_devise_mappings[0][0].to_s
  end

  def self.class_name_for(scope)
    $rusp_devise_mappings.each { |m| return m[1].to_s if m[0] == scope.to_s }
    Rusp::Inflect.camelize(scope.to_s)
  end

  #: (untyped) -> singleton(Rusp::Record)
  def self.model_for(scope)
    Rusp::Record.model_class(class_name_for(scope))
  end

  def self.register_model(class_name, modules)
    $rusp_devise_modules[class_name] = modules
    nil
  end

  # The modules of the scope's model (the default set before the model loaded).
  def self.modules_for(scope)
    m = $rusp_devise_modules[class_name_for(scope)]
    m.nil? ? %w[database_authenticatable registerable recoverable rememberable validatable] : m
  end

  # The token a reset or confirmation link carries, and what the table keeps
  # of it (an HMAC of the token: a leaked table does not hold live tokens).
  def self.friendly_token
    SecureRandom.urlsafe_base64(15).tr("lIO0", "sxyz")
  end

  def self.token_digest(column, raw)
    Rusp.hmac_sha256_hex(Rusp.secret + "devise." + column, raw.to_s)
  end

  # What a scope's routes and links need to know (devise_mapping in views).
  class Mapping
    attr_reader :name

    def initialize(name)
      @name = name
    end

    def modules; Devise.modules_for(@name); end
    def database_authenticatable?; modules.include?("database_authenticatable"); end
    def registerable?; modules.include?("registerable"); end
    def recoverable?; modules.include?("recoverable"); end
    def rememberable?; modules.include?("rememberable"); end
    def confirmable?; modules.include?("confirmable"); end
    def lockable?; modules.include?("lockable"); end
    def omniauthable?; modules.include?("omniauthable"); end
    def validatable?; modules.include?("validatable"); end
    def trackable?; modules.include?("trackable"); end
    def timeoutable?; modules.include?("timeoutable"); end
  end

  # devise_parameter_sanitizer.permit(:sign_up, keys: [:name]): the
  # attributes each action takes beyond email and the passwords.
  class ParameterSanitizer
    def initialize(params, scope)
      @params = params
      @scope = scope
      @extra = { "sign_up" => [""], "sign_in" => [""], "account_update" => [""] }
      @extra.each_value(&:clear)
    end

    def permit(action, keys: nil, except: nil)
      list = @extra[action.to_s] ||= [""].first(0)
      keys&.each { |k| list << k.to_s unless list.include?(k.to_s) }
      except&.each { |k| list.delete(k.to_s) }
      nil
    end

    def base(action)
      case action.to_s
      when "sign_in" then %w[email password remember_me]
      when "sign_up" then %w[email password password_confirmation]
      else %w[email password password_confirmation current_password]
      end
    end

    # The params of the scope the action takes.
    def sanitize(action)
      keys = base(action) + (@extra[action.to_s] || [""].first(0))
      @params.fetch(@scope, {}).permit(*keys)
    end
  end
end

module Rusp
  class Record
    # devise :database_authenticatable, :registerable, :validatable, ...
    # (rusp build gives the model the virtual attributes: integration.rusp's
    # model_macro line)
    def self.devise(*modules, **_opts)
      names = modules.map(&:to_s)
      Devise.register_model(name.to_s, names)
      before_validation :rusp_devise_normalize_keys
      if names.include?("validatable")
        validates :email, presence: true, if: :rusp_devise_email_required?
        validates :email, format: { with: Devise.email_regexp }, allow_blank: true, if: :rusp_devise_email_changed?
        validates :email, uniqueness: { case_sensitive: false }, allow_blank: true, if: :rusp_devise_email_changed?
        validates :password, presence: true, confirmation: true, if: :rusp_devise_password_required?
        validates :password, length: { within: Devise.password_length }, allow_blank: true
      end
      nil
    end

    def self.devise_modules
      Devise.modules_for(Rusp::Record.underscore(name.to_s))
    end

    # password= sets the digest (the model_macro's writers call this)
    def rusp_macro_assign(macro, attr, value)
      return nil unless macro == "devise" && attr == "password"
      write_attribute("encrypted_password", Rusp::BCrypt.create(value.to_s)) unless value.nil? || value.to_s.empty?
      nil
    end

    def valid_password?(plain)
      d = read_attribute("encrypted_password").to_s
      !d.empty? && Rusp::BCrypt.verify_digest(plain.to_s, d)
    end

    def rusp_devise_password_required?
      !persisted? || !rusp_devise_extra("password").nil? || !rusp_devise_extra("password_confirmation").nil?
    end

    def rusp_devise_email_required?; true; end

    def rusp_devise_email_changed?
      !persisted? || attribute_changed?("email")
    end

    def rusp_devise_extra(n)
      e = @extra
      e.nil? ? nil : e[n]
    end

    # email, stripped and lower-cased (config.strip_whitespace_keys, case_insensitive_keys)
    def rusp_devise_normalize_keys
      v = read_attribute("email")
      return nil if v.nil?
      s = v.to_s
      s = s.strip if Devise::CONFIG.strip_whitespace_keys.to_a.map(&:to_s).include?("email")
      s = s.downcase if Devise::CONFIG.case_insensitive_keys.to_a.map(&:to_s).include?("email")
      write_attribute("email", s) if s != v.to_s
      nil
    end

    def active_for_authentication?
      return false if has_attribute?("locked_at") && !read_attribute("locked_at").nil? && self.class.devise_modules.include?("lockable")
      true
    end

    def confirmed?
      !has_attribute?("confirmed_at") || !read_attribute("confirmed_at").nil?
    end

    def confirmation_required?
      self.class.devise_modules.include?("confirmable") && !confirmed?
    end

    def confirm
      write_attribute("confirmed_at", Time.now.utc.strftime("%Y-%m-%d %H:%M:%S")) if has_attribute?("confirmed_at")
      save(validate: false)
    end

    def access_locked?
      has_attribute?("locked_at") && !read_attribute("locked_at").nil?
    end

    # trackable: the sign-in counters, when the table has them
    def update_tracked_fields!(ip)
      return nil unless has_attribute?("sign_in_count")
      now = Time.now.utc.strftime("%Y-%m-%d %H:%M:%S")
      write_attribute("last_sign_in_at", read_attribute("current_sign_in_at")) if has_attribute?("last_sign_in_at")
      write_attribute("current_sign_in_at", now) if has_attribute?("current_sign_in_at")
      write_attribute("last_sign_in_ip", read_attribute("current_sign_in_ip")) if has_attribute?("last_sign_in_ip")
      write_attribute("current_sign_in_ip", ip.to_s) if has_attribute?("current_sign_in_ip")
      write_attribute("sign_in_count", read_attribute("sign_in_count").to_i + 1)
      save(validate: false)
      nil
    end

    # recoverable: a reset link by mail (the raw token in the link, its digest in the table)
    def send_reset_password_instructions
      raw = Devise.friendly_token
      write_attribute("reset_password_token", Devise.token_digest("reset_password_token", raw))
      write_attribute("reset_password_sent_at", Time.now.utc.strftime("%Y-%m-%d %H:%M:%S")) if has_attribute?("reset_password_sent_at")
      save(validate: false)
      Devise::Mailer.reset_password_instructions(self, raw).deliver_now
      raw
    end

    def reset_password_period_valid?
      return true unless has_attribute?("reset_password_sent_at")
      t = read_attribute("reset_password_sent_at")
      return false if t.nil?
      cutoff = Time.now.utc - Devise::CONFIG.reset_password_within.to_i
      return t > cutoff if t.is_a?(Time)
      t.to_s[0, 19] > cutoff.strftime("%Y-%m-%d %H:%M:%S") # (the column's UTC text, as it was written)
    end

    def reset_password(new_password, new_password_confirmation)
      if new_password.to_s.empty?
        errors.add(:password, :blank)
        return false
      end
      self.password = new_password
      self.password_confirmation = new_password_confirmation
      write_attribute("reset_password_token", nil)
      write_attribute("reset_password_sent_at", nil) if has_attribute?("reset_password_sent_at")
      save
    end

    # The record for a sign-in (email as configured: stripped, lower case).
    def self.find_for_authentication(conditions)
      email = conditions[:email] || conditions["email"]
      return nil if email.nil?
      find_by(email: email.to_s.strip.downcase)
    end

    def self.find_for_database_authentication(conditions)
      find_for_authentication(conditions)
    end

    def self.send_reset_password_instructions(attributes)
      email = (attributes[:email] || attributes["email"]).to_s.strip.downcase
      rec = find_by(email: email)
      if rec.nil?
        rec = new
        rec.write_attribute("email", email)
        rec.errors.add(:email, email.empty? ? :blank : :not_found)
        return rec
      end
      rec.send_reset_password_instructions
      rec
    end

    def self.reset_password_by_token(attributes)
      raw = (attributes[:reset_password_token] || attributes["reset_password_token"]).to_s
      rec = raw.empty? ? nil : find_by(reset_password_token: Devise.token_digest("reset_password_token", raw))
      if rec.nil?
        rec = new
        rec.errors.add(:reset_password_token, :invalid)
        return rec
      end
      unless rec.reset_password_period_valid?
        rec.errors.add(:reset_password_token, :expired)
        return rec
      end
      rec.reset_password(attributes[:password] || attributes["password"], attributes[:password_confirmation] || attributes["password_confirmation"])
      rec
    end

    # update_with_password(params): the current password first (registrations#update)
    def update_with_password(params)
      cur = params[:current_password] || params["current_password"]
      attrs = { "" => "" }
      attrs.clear
      params.each { |k, v| attrs[k.to_s] = v unless k.to_s == "current_password" }
      if attrs["password"].to_s.empty?
        attrs.delete("password")
        attrs.delete("password_confirmation")
      end
      unless valid_password?(cur)
        assign_attributes(attrs)
        valid?
        errors.add(:current_password, cur.to_s.empty? ? :blank : :invalid)
        return false
      end
      update(attrs)
    end
  end

  class Router
    # devise_for :users, controllers: { registrations: "users/registrations" },
    #   skip: [:registrations], only: [:sessions], path: "auth",
    #   path_names: { sign_in: "login", sign_out: "logout", sign_up: "register" }
    def devise_for(*resources, controllers: nil, skip: nil, only: nil, path: nil, path_names: nil, class_name: nil,
                   sign_out_via: nil, singular: nil, **_opts)
      resources.each do |res|
        plural = res.to_s
        scope = singular.nil? ? Rusp::Inflect.singularize(plural) : singular.to_s
        Devise.add_mapping(scope, class_name.nil? ? Rusp::Inflect.camelize(scope) : class_name.to_s)
        base = "/" + (path.nil? ? plural : path.to_s).delete_prefix("/")
        base = "" if base == "/"
        mods = Devise.modules_for(scope)
        parts = %w[sessions passwords registrations confirmations unlocks]
        parts = parts.select { |x| only.map(&:to_s).include?(x) } unless only.nil?
        skipped = skip.nil? ? [""].first(0) : (skip.is_a?(Array) ? skip.map(&:to_s) : [skip.to_s])
        parts = [""].first(0) if skipped.include?("all")
        parts = parts.reject { |x| skipped.include?(x) }
        pn = path_names.nil? ? {} : path_names
        sign_in = (pn[:sign_in] || "sign_in").to_s
        sign_out = (pn[:sign_out] || "sign_out").to_s
        sign_up = (pn[:sign_up] || "sign_up").to_s
        via = (sign_out_via || Devise::CONFIG.sign_out_via).to_s
        parts.each do |part|
          ctrl = "devise/#{part}"
          unless controllers.nil?
            c = controllers[part.to_sym]
            ctrl = c.to_s unless c.nil?
          end
          case part
          when "sessions"
            next unless mods.include?("database_authenticatable")
            get "#{base}/#{sign_in}", to: "#{ctrl}#new", as: "new_#{scope}_session"
            post "#{base}/#{sign_in}", to: "#{ctrl}#create", as: "#{scope}_session"
            if via == "get"
              get "#{base}/#{sign_out}", to: "#{ctrl}#destroy", as: "destroy_#{scope}_session"
            else
              delete "#{base}/#{sign_out}", to: "#{ctrl}#destroy", as: "destroy_#{scope}_session"
            end
          when "passwords"
            next unless mods.include?("recoverable")
            p = "#{base}/#{(pn[:password] || "password")}"
            get "#{p}/new", to: "#{ctrl}#new", as: "new_#{scope}_password"
            get "#{p}/edit", to: "#{ctrl}#edit", as: "edit_#{scope}_password"
            patch p, to: "#{ctrl}#update", as: "#{scope}_password"
            put p, to: "#{ctrl}#update"
            post p, to: "#{ctrl}#create"
          when "registrations"
            next unless mods.include?("registerable")
            r = base + (pn[:registration].nil? ? "" : "/" + pn[:registration].to_s)
            get "#{r}/#{pn[:cancel] || "cancel"}", to: "#{ctrl}#cancel", as: "cancel_#{scope}_registration"
            get "#{r}/#{sign_up}", to: "#{ctrl}#new", as: "new_#{scope}_registration"
            get "#{r}/#{pn[:edit] || "edit"}", to: "#{ctrl}#edit", as: "edit_#{scope}_registration"
            patch(r.empty? ? "/" : r, to: "#{ctrl}#update", as: "#{scope}_registration")
            put(r.empty? ? "/" : r, to: "#{ctrl}#update")
            delete(r.empty? ? "/" : r, to: "#{ctrl}#destroy")
            post(r.empty? ? "/" : r, to: "#{ctrl}#create")
          when "confirmations"
            next unless mods.include?("confirmable")
            c = "#{base}/#{(pn[:confirmation] || "confirmation")}"
            get "#{c}/new", to: "#{ctrl}#new", as: "new_#{scope}_confirmation"
            get c, to: "#{ctrl}#show", as: "#{scope}_confirmation"
            post c, to: "#{ctrl}#create"
          when "unlocks"
            next unless mods.include?("lockable")
            u = "#{base}/#{(pn[:unlock] || "unlock")}"
            get "#{u}/new", to: "#{ctrl}#new", as: "new_#{scope}_unlock"
            get u, to: "#{ctrl}#show", as: "#{scope}_unlock"
            post u, to: "#{ctrl}#create"
          end
        end
      end
      nil
    end

    # devise_scope :user do ... end: routes to Devise's controllers for that scope
    def devise_scope(scope, &block)
      Devise.add_mapping(scope.to_s, Rusp::Inflect.camelize(scope.to_s))
      instance_eval(&block)
    end
  end

  class Controller
    # ---- the signed-in user (scope :user) -----------------------------------------

    def current_user
      return @rusp_devise_user if @rusp_devise_user_read
      @rusp_devise_user_read = true
      @rusp_devise_user = rusp_devise_find_user
    end

    #: () -> untyped
    def rusp_devise_find_user
      id = session.raw("rusp_devise.user")
      klass = Devise.model_for("user")
      unless id.nil? || id.empty?
        u = klass.find_by(id: id)
        return u unless u.nil?
      end
      # rememberable: the signed cookie, once the session has ended
      rem = cookies.signed["remember_user_token"]
      return nil if rem.nil? || rem.to_s.empty?
      u = klass.find_by(id: rem.to_s)
      session["rusp_devise.user"] = u.id.to_s unless u.nil?
      u
    end

    def user_signed_in?
      !current_user.nil?
    end

    def user_session
      session
    end

    def devise_controller?
      false
    end

    # (Devise's own pages skip it: an app's before_action :authenticate_user! reaches them too)
    def authenticate_user!(**_opts)
      return nil if devise_controller? || !current_user.nil?
      if request.format.to_s.include?("json") || request.xhr?
        render json: { "error" => "You need to sign in or sign up before continuing." }, status: :unauthorized
        return nil
      end
      session["user_return_to"] = request.fullpath if request.get?
      redirect_to rusp_route_path("new_user_session", []), alert: "You need to sign in or sign up before continuing."
      nil
    end

    # sign_in(user) / sign_in(:user, user)
    def sign_in(resource_or_scope, resource = nil, **_opts)
      rec = resource.nil? ? resource_or_scope : resource
      session["rusp_devise.user"] = rec.id.to_s
      @rusp_devise_user = rec
      @rusp_devise_user_read = true
      rec.update_tracked_fields!(request.remote_ip) if rec.respond_to?(:update_tracked_fields!)
      rec
    end

    def bypass_sign_in(resource, scope: nil)
      session["rusp_devise.user"] = resource.id.to_s
      @rusp_devise_user = resource
      @rusp_devise_user_read = true
      resource
    end

    def sign_out(_scope = nil)
      session.delete("rusp_devise.user")
      cookies.delete("remember_user_token")
      @rusp_devise_user = nil
      @rusp_devise_user_read = true
      true
    end

    def sign_out_all_scopes(_lock = true)
      sign_out
    end

    def remember_me(resource)
      cookies.signed["remember_user_token"] = { value: resource.id.to_s, expires_in: Devise::CONFIG.remember_for.to_i, httponly: true }
      nil
    end

    def forget_me(_resource)
      cookies.delete("remember_user_token")
      nil
    end

    def store_location_for(_scope, location)
      session["user_return_to"] = location.to_s
      nil
    end

    def stored_location_for(_scope)
      v = session.raw("user_return_to")
      session.delete("user_return_to")
      v
    end

    def after_sign_in_path_for(_resource)
      loc = stored_location_for(:user)
      return loc unless loc.nil? || loc.empty?
      Rusp::NAMED_ROUTES.key?("user_root") ? rusp_route_path("user_root", []) : rusp_devise_root
    end

    def after_sign_out_path_for(_scope)
      rusp_devise_root
    end

    def rusp_devise_root
      Rusp::NAMED_ROUTES.key?("root") ? rusp_route_path("root", []) : "/"
    end

    def signed_in_root_path(_resource)
      rusp_devise_root
    end

    # ---- the scope's paths, as Devise names them (session_path(:user)) -----------

    def devise_mapping
      Devise::Mapping.new(Devise.default_scope)
    end

    def session_path(scope = nil, *a); rusp_route_path("#{rusp_devise_scope(scope)}_session", a); end
    def new_session_path(scope = nil, *a); rusp_route_path("new_#{rusp_devise_scope(scope)}_session", a); end
    def destroy_session_path(scope = nil, *a); rusp_route_path("destroy_#{rusp_devise_scope(scope)}_session", a); end
    def registration_path(scope = nil, *a); rusp_route_path("#{rusp_devise_scope(scope)}_registration", a); end
    def new_registration_path(scope = nil, *a); rusp_route_path("new_#{rusp_devise_scope(scope)}_registration", a); end
    def edit_registration_path(scope = nil, *a); rusp_route_path("edit_#{rusp_devise_scope(scope)}_registration", a); end
    def cancel_registration_path(scope = nil, *a); rusp_route_path("cancel_#{rusp_devise_scope(scope)}_registration", a); end
    def password_path(scope = nil, *a); rusp_route_path("#{rusp_devise_scope(scope)}_password", a); end
    def new_password_path(scope = nil, *a); rusp_route_path("new_#{rusp_devise_scope(scope)}_password", a); end
    def edit_password_path(scope = nil, *a); rusp_route_path("edit_#{rusp_devise_scope(scope)}_password", a); end
    def edit_password_url(scope = nil, *a); rusp_route_url("edit_#{rusp_devise_scope(scope)}_password", a); end
    def confirmation_path(scope = nil, *a); rusp_route_path("#{rusp_devise_scope(scope)}_confirmation", a); end
    def new_confirmation_path(scope = nil, *a); rusp_route_path("new_#{rusp_devise_scope(scope)}_confirmation", a); end
    def confirmation_url(scope = nil, *a); rusp_route_url("#{rusp_devise_scope(scope)}_confirmation", a); end
    def unlock_path(scope = nil, *a); rusp_route_path("#{rusp_devise_scope(scope)}_unlock", a); end
    def new_unlock_path(scope = nil, *a); rusp_route_path("new_#{rusp_devise_scope(scope)}_unlock", a); end
    def unlock_url(scope = nil, *a); rusp_route_url("#{rusp_devise_scope(scope)}_unlock", a); end

    # a scope given as :user, "user" or a record (its model's name)
    def rusp_devise_scope(x)
      return Devise.default_scope if x.nil?
      return x.to_s if x.is_a?(Symbol) || x.is_a?(String)
      Rusp::Record.underscore(x.class.name.to_s.split("::").last.to_s)
    end
  end
end
