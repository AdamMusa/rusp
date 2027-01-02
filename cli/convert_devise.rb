# rusp convert: an app whose users sign in with Devise gets Rusp's own
# authentication in its place (cli/auth.rb, what `rusp new` writes), at
# Devise's paths and under Devise's route names:
#
#   devise :database_authenticatable, ...   Rusp's User model (Rusp::SecurePassword, its sessions)
#   encrypted_password                      renamed password_digest by a migration (both bcrypt:
#                                           existing passwords still sign in)
#   devise_for :users                       Rusp's sign-in, sign-up and password routes at
#                                           /users/sign_in, /users/sign_up, /users/password
#   authenticate_user!, user_signed_in?     require_authentication, authenticated?
#   Devise::Test::IntegrationHelpers        SignInHelpers (sign_in user / sign_out), in test_helper.rb
#   app/views/devise, initializer, locale   left out (Rusp's pages, its settings and messages)
#
# What Rusp's authentication does not have (lockable, timeoutable,
# omniauthable, custom Devise controllers) goes to CONVERSION.md.
module RuspCLI
  $cv_devise = false                  # the app signs users in with Devise (convert_devise_app?)
  $cv_devise_notes = [""].first(0)    # what CONVERSION.md lists under "To check"

  # Devise's route names for the routes Rusp's authentication draws at Devise's paths.
  DEVISE_ROUTE_NAMES = [
    ["get", "/users/sign_in", "sessions#new", "new_user_session"],
    ["post", "/users/sign_in", "sessions#create", "user_session"],
    ["delete", "/users/sign_out", "sessions#destroy", "destroy_user_session"],
    ["get", "/users/sign_up", "registrations#new", "new_user_registration"],
    ["post", "/users", "registrations#create", "user_registration"],
    ["get", "/users/password/new", "passwords#new", "new_user_password"],
    ["post", "/users/password", "passwords#create", "user_password"]
  ]

  # Devise's redirect hooks, as Devise defines them, in the Authentication
  # concern: an app's own after_sign_in_path_for (its controllers) wins.
  DEVISE_HOOKS = <<~'RUBY'

      # Devise's hooks (rusp convert): where sign-in, sign-up and sign-out
      # send a user. Override them in a controller, as with Devise.
      def after_sign_in_path_for(resource)
        stored_location_for(resource) || "/"
      end

      def after_sign_up_path_for(resource)
        after_sign_in_path_for(resource)
      end

      def after_sign_out_path_for(scope)
        "/"
      end

      # The page a visitor asked for before signing in (require_authentication keeps it).
      def stored_location_for(resource)
        url = session[:return_to]
        session.delete(:return_to)
        url.nil? || url.to_s.empty? ? nil : url.to_s
      end

      def store_location_for(scope, location)
        session[:return_to] = location.to_s
      end
  RUBY

  # Devise modules Rusp's authentication covers (the rest: a human).
  DEVISE_COVERED = %w[database_authenticatable registerable recoverable rememberable validatable confirmable trackable]

  # Rusp's authentication paths -> Devise's (in the files `rusp new` wrote).
  DEVISE_PATHS = [["\"/sign_in\"", "\"/users/sign_in\""], ["\"/sign_up\"", "\"/users/sign_up\""],
                  ["\"/sign_out\"", "\"/users/sign_out\""], ["\"/passwords", "\"/users/password"]]

  # The app's User model calls `devise :database_authenticatable` and its
  # routes `devise_for :users`.
  #: (String) -> bool
  def self.convert_devise_app?(src)
    model = File.join(src, "app/models/user.rb")
    routes = File.join(src, "config/routes.rb")
    return false unless File.exist?(model) && File.exist?(routes)
    call = devise_call(File.read(model).lines)
    return false if call.empty? || !devise_modules(call[2].to_s).include?("database_authenticatable")
    File.read(routes).lines.any? { |l| gen_strip_comment(l).match?(/\A\s*devise_for\s*\(?\s*:users\b/) }
  end

  # The model's `devise ...` call: [first line index, last line index, its text], or [].
  #: (Array[String]) -> Array[untyped]
  def self.devise_call(lines)
    i = lines.index { |l| gen_strip_comment(l).match?(/\A\s*devise\s*\(?\s*:/) }
    return [] if i.nil?
    j = i
    text = gen_strip_comment(lines[i]).strip
    while text.end_with?(",") && j + 1 < lines.size
      j += 1
      text = text + " " + gen_strip_comment(lines[j]).strip
    end
    [i, j, text]
  end

  #: (String) -> Array[String]
  def self.devise_modules(call)
    call.delete_prefix("devise").scan(/(?:\A|[\s,(]):(\w+)/).map { |m| m[0].to_s }
  end

  # Devise.setup's settings the conversion carries over (uncommented lines).
  #: (String) -> Hash[String, String]
  def self.devise_settings(src)
    out = { "password_min" => "6", "redirect_status" => "found", "error_status" => "ok", "pepper" => "", "keys" => "" }
    f = File.join(src, "config/initializers/devise.rb")
    return out unless File.exist?(f)
    File.read(f).each_line do |l|
      code = gen_strip_comment(l).strip
      if (m = code.match(/\Aconfig\.password_length\s*=\s*(\d+)\s*\.\./))
        out["password_min"] = m[1].to_s
      elsif (m = code.match(/\Aconfig\.responder\.redirect_status\s*=\s*:(\w+)/))
        out["redirect_status"] = m[1].to_s
      elsif (m = code.match(/\Aconfig\.responder\.error_status\s*=\s*:(\w+)/))
        out["error_status"] = m[1].to_s
      elsif code.match?(/\Aconfig\.pepper\s*=/)
        out["pepper"] = "yes"
      elsif (m = code.match(/\Aconfig\.authentication_keys\s*=\s*(.+)\z/))
        out["keys"] = m[1].to_s unless m[1].to_s.match?(/\A\[\s*:email\s*\]\z/)
      end
    end
    out
  end

  # After the app's files are copied over `rusp new`'s: Rusp's
  # authentication (which rusp new wrote) takes Devise's place.
  #: (String) -> void
  def self.convert_devise(dest)
    src = $cv_src
    cfg = devise_settings(src)
    model = File.join(dest, "app/models/user.rb")
    mods = devise_modules(devise_call(File.read(model).lines)[2].to_s)
    convert_devise_model(model, mods, cfg)
    convert_devise_migrations(src, dest, mods)
    convert_devise_routes(File.join(dest, "config/routes.rb"))
    convert_devise_auth_files(dest, mods, cfg)
    convert_devise_app_code(dest)
    convert_devise_tests(dest)
    convert_devise_views(dest, mods, cfg)
    convert_devise_leave_out(src, dest)
    (mods - DEVISE_COVERED).each do |m|
      $cv_devise_notes << "Devise's :#{m} (app/models/user.rb) has no counterpart in Rusp's authentication: it was dropped; add what it did by hand"
    end
    if mods.include?("confirmable")
      $cv_devise_notes << "Devise's :confirmable: users confirmed before keep it (confirmed_at copied to email_confirmed_at); " \
                          "Rusp lets an unconfirmed user sign in: use `before_action :require_confirmed_email` where Devise refused them"
    end
    if mods.include?("trackable")
      $cv_devise_notes << "Devise's :trackable columns (sign_in_count, current_sign_in_at, ...) stay but are no longer updated"
    end
    if cfg["pepper"] == "yes"
      $cv_devise_notes << "config.pepper was set in Devise's initializer: Devise's digests include it, so existing passwords do not sign in " \
                          "until they are reset (Rusp's digests have no pepper)"
    end
    unless cfg["keys"].empty?
      $cv_devise_notes << "Devise signed in with #{cfg["keys"]}: Rusp's authentication signs in with the email address"
    end
  end

  # The `devise` call becomes Rusp's User model: its macros where the call
  # was, its private methods at the end of the class.
  #: (String, Array[String], Hash[String, String]) -> void
  def self.convert_devise_model(path, mods, cfg)
    lines = File.read(path).lines
    call = devise_call(lines)
    return if call.empty?
    body = AUTH_USER_MODEL.lines[1..-2].to_a # (between `class User < ApplicationRecord` and its `end`)
    cut = body.index { |l| l.strip == "private" } || body.size
    pub = body[0, cut].to_a
    priv = body[cut..].to_a.join
    min = cfg["password_min"].to_s
    priv = priv.sub("(minimum is 8 characters)\") if plain.length < 8", "(minimum is #{min} characters)\") if plain.length < #{min}")
    ind = lines[call[0].to_i][/\A\s*/].to_s
    head = "#{ind}# Rusp's authentication (rusp convert: it was `devise #{mods.map { |m| ":" + m }.join(", ")}`)\n"
    out = lines[0, call[0].to_i].to_a + [head] + pub.map { |l| l.strip.empty? ? "\n" : ind + l.sub(/\A  /, "") } + lines[(call[1].to_i + 1)..].to_a
    last = out.rindex { |l| l.match?(/\A\s*end\s*\z/) }
    return if last.nil?
    out.insert(last, "\n" + priv.lines.map { |l| l.strip.empty? ? "\n" : ind + l.sub(/\A  /, "") }.join)
    File.write(path, out.join)
    $cv_rewritten << ["app/models/user.rb", "`devise` became Rusp's authentication (has_secure_password, its sessions)"]
  end

  # Rusp's users migration (the app has its users table) goes; one
  # migration renames encrypted_password to password_digest and adds the
  # columns Rusp's authentication reads.
  #: (String, String, Array[String]) -> void
  def self.convert_devise_migrations(src, dest, mods)
    mine = Dir.glob(File.join(dest, "db/migrate/*_create_users.rb")).reject { |f| File.exist?(File.join(src, "db/migrate", File.basename(f))) }
    mine.each { |f| File.delete(f) }
    schema = Dir.glob(File.join(src, "db/migrate/*.rb")).map { |f| File.read(f) }.join + (File.exist?(File.join(src, "db/schema.rb")) ? File.read(File.join(src, "db/schema.rb")) : "")
    add = [["email_confirmed_at", ":datetime", ""], ["otp_secret", ":string", ""], ["otp_required", ":boolean", ", null: false, default: false"],
           ["otp_last_step", ":integer", ", null: false, default: 0"], ["otp_recovery_codes", ":text", ""],
           ["magic_link_nonce", ":integer", ", null: false, default: 0"], ["admin", ":boolean", ", null: false, default: false"]]
    body = +"    rename_column :users, :encrypted_password, :password_digest\n"
    add.each do |c|
      next if schema.match?(/\b(?:t\.\w+|add_column\s+:users,)\s+[:"']#{c[0]}\b/)
      body << "    add_column :users, :#{c[0]}, #{c[1]}#{c[2]}\n"
    end
    if mods.include?("confirmable") && schema.match?(/[:"']confirmed_at\b/)
      body << "    execute \"UPDATE users SET email_confirmed_at = confirmed_at\"\n"
    end
    v = Time.now.utc.strftime("%Y%m%d%H%M%S").to_i
    Dir.glob(File.join(dest, "db/migrate/*.rb")).each { |f| n = File.basename(f).split("_").first.to_i; v = n + 1 if n >= v }
    rel = "db/migrate/#{v}_devise_users_to_rusp_authentication.rb"
    File.write(File.join(dest, rel), "# rusp convert: Devise's users table for Rusp's authentication. Both digests\n" \
                                     "# are bcrypt, so existing passwords still sign in.\n" \
                                     "class DeviseUsersToRuspAuthentication < ActiveRecord::Migration[8.1]\n  def change\n#{body}  end\nend\n")
    $cv_rewritten << [rel, "new: encrypted_password renamed password_digest, the columns Rusp's authentication reads added"]
  end

  # `devise_for :users` becomes Rusp's authentication routes at Devise's
  # paths, with Devise's route names beside Rusp's.
  #: (String) -> void
  def self.convert_devise_routes(path)
    lines = File.read(path).lines
    i = lines.index { |l| gen_strip_comment(l).match?(/\A\s*devise_for\s*\(?\s*:users\b/) }
    return if i.nil?
    j = i
    text = gen_strip_comment(lines[i]).strip
    depth = text.count("{([") - text.count("})]")
    while (text.end_with?(",") || depth > 0) && j + 1 < lines.size
      j += 1
      t = gen_strip_comment(lines[j]).strip
      text = text + " " + t
      depth += t.count("{([") - t.count("})]")
    end
    opts = text.sub(/\A\s*devise_for\s*\(?\s*:users\s*,?\s*/, "").strip
    ind = lines[i][/\A\s*/].to_s
    block = +"#{ind}# Rusp's authentication at Devise's paths (rusp convert: it was `#{text}`)\n"
    AUTH_ROUTES.each_line do |l|
      r = l.strip
      DEVISE_PATHS.each { |p| r = r.gsub(p[0], p[1]) }
      block << ind << r << "\n"
    end
    block << "#{ind}# Devise's route names\n"
    DEVISE_ROUTE_NAMES.each { |d| block << "#{ind}#{d[0]} #{d[1].dump}, to: #{d[2].dump}, as: #{d[3].dump}\n" }
    File.write(path, (lines[0, i].to_a + [block] + lines[(j + 1)..].to_a).join)
    $cv_rewritten << ["config/routes.rb", "devise_for :users became Rusp's authentication routes at Devise's paths"]
    return if opts.empty?
    $cv_devise_notes << "`devise_for :users, #{opts}`: Rusp's sign-in, sign-up and password controllers took Devise's; carry over what the options changed by hand"
  end

  # The files rusp new wrote for its authentication: Devise's paths,
  # messages and statuses, and the Devise form's user[...] fields.
  #: (String, Array[String], Hash[String, String]) -> void
  def self.convert_devise_auth_files(dest, mods, cfg)
    files = Dir.glob(File.join(dest, "app/controllers/{concerns/authentication,sessions,registrations,passwords,confirmations,two_factor,magic_links}_controller.rb")) +
            [File.join(dest, "app/controllers/concerns/authentication.rb")] +
            Dir.glob(File.join(dest, "app/views/{sessions,registrations,passwords,confirmations,two_factor,magic_links}/*.erb")) +
            Dir.glob(File.join(dest, "app/controllers/admin/*.rb"))
    redirect = cfg["redirect_status"].to_s
    error = cfg["error_status"].to_s
    files.uniq.each do |f|
      next unless File.exist?(f)
      rel = f.delete_prefix(dest + "/")
      if File.exist?(File.join($cv_src, rel)) # (the app's own file of that name, copied over rusp new's)
        if rel.match?(%r{\Aapp/controllers/(sessions|registrations|passwords)_controller\.rb\z})
          $cv_devise_notes << "#{rel} is the app's own, so Rusp's authentication has none of its own there: make it do Rusp's sign-in " \
                              "(cli/auth.rb's, as `rusp generate authentication` writes it in a new app)"
        end
        next
      end
      s = File.read(f)
      t = s.dup
      DEVISE_PATHS.each { |p| t = t.gsub(p[0], p[1]) }
      t = t.gsub("\"Please sign in first.\"", "\"You need to sign in or sign up before continuing.\"")
      case File.basename(f)
      when "sessions_controller.rb"
        t = t.gsub(/params\[:(email|password|remember_me)\]/) { "(params[:#{$1}] || params.fetch(:user, {})[:#{$1}])" }
        t = t.sub("redirect_to after_authentication_url, notice: \"Signed in.\"", "redirect_to after_sign_in_path_for(user), notice: \"Signed in successfully.\", status: :#{redirect}")
        # (Devise's pages: a form for a User, the failure in the flash the layout shows)
        t = t.sub("@error = \"Try another email address or password.\"",
                  "@error = \"Invalid Email or password.\"\n      flash.now[:alert] = @error\n      @user = User.new(email: (params[:email] || params.fetch(:user, {})[:email]).to_s)")
        t = t.sub(/def new\n(\s*)end/) { "def new\n#{$1}  @user = User.new\n#{$1}end" }
        t = t.sub("render :new, status: :unprocessable_entity", "render :new, status: :#{error}")
        # (signed out: to the root, as Devise's after_sign_out_path_for)
        t = t.sub("redirect_to \"/users/sign_in\", notice: \"Signed out.\", status: :see_other",
                  "redirect_to after_sign_out_path_for(:user), notice: \"Signed out successfully.\", status: :#{redirect}")
      when "registrations_controller.rb"
        t = t.sub(/^\s*send_email_confirmation\(@user\)\n/, "") unless mods.include?("confirmable")
        t = t.sub(/redirect_to "\/", notice: "[^"]*"/, "redirect_to after_sign_up_path_for(@user), notice: \"Welcome! You have signed up successfully.\", status: :#{redirect}")
        t = t.sub("render :new, status: :unprocessable_entity", "render :new, status: :#{error}")
        keys = devise_sign_up_keys(dest)
        t = t.sub("permit(:email, :password, :password_confirmation)", "permit(:email, :password, :password_confirmation#{keys.map { |k| ", :" + k }.join})") unless keys.empty?
      when "authentication.rb"
        last = t.rindex(/^end\s*\z/)
        t = t[0, last].to_s + DEVISE_HOOKS.gsub(/^(?=.)/, "  ") + t[last..].to_s unless last.nil? || t.include?("def after_sign_in_path_for")
      when "passwords_controller.rb"
        t = t.gsub(/params\[:email\]/) { "(params[:email] || params.fetch(:user, {})[:email])" }
        t = t.sub(/def new\n(\s*)end/) { "def new\n#{$1}  @user = User.new\n#{$1}end" }
      end
      next if t == s
      File.write(f, t)
      $cv_rewritten << [rel, "Rusp's authentication at Devise's paths, with Devise's messages"]
    end
  end

  # devise_parameter_sanitizer.permit(:sign_up, keys: [:name]) in the app's controllers.
  #: (String) -> Array[String]
  def self.devise_sign_up_keys(dest)
    out = [""].first(0)
    Dir.glob(File.join(dest, "app/controllers/**/*.rb")).each do |f|
      File.read(f).scan(/devise_parameter_sanitizer\.permit\(\s*:sign_up\s*,\s*keys:\s*\[([^\]]*)\]/).each do |m|
        m[0].to_s.scan(/:(\w+)/).each { |k| out << k[0].to_s unless out.include?(k[0].to_s) || %w[email password password_confirmation].include?(k[0].to_s) }
      end
    end
    out
  end

  # Devise's helpers in the app's code, as Rusp's authentication names them.
  #: (String) -> void
  def self.convert_devise_app_code(dest)
    Dir.glob(File.join(dest, "{app,test,lib}/**/*.{rb,erb}")).each do |f|
      s = File.read(f)
      t = s.gsub(/\bauthenticate_user!/, "require_authentication").gsub(/\buser_signed_in\?/, "authenticated?")
      t = convert_devise_sanitizer(t) if t.include?("configure_permitted_parameters")
      next if t == s
      File.write(f, t)
      rel = f.delete_prefix(dest + "/")
      $cv_rewritten << [rel, "Devise's helpers as Rusp's authentication names them (authenticate_user! -> require_authentication, user_signed_in? -> authenticated?)"]
    end
    ctrl = File.join(dest, "app/controllers/application_controller.rb")
    if File.exist?(ctrl)
      s = File.read(ctrl)
      unless s.include?("include Authentication")
        File.write(ctrl, s.sub(/(class ApplicationController < [\w:]+\n)/) { |m| m + "  include Authentication\n" })
      end
    end
    Dir.glob(File.join(dest, "{app,lib}/**/*.{rb,erb}")).each do |f|
      rel = f.delete_prefix(dest + "/")
      File.read(f).each_line.with_index do |l, n|
        code = gen_strip_comment(l)
        if (m = code.match(/\b(Devise::\w+|warden|devise_mapping|resource_name|devise_controller\?)/))
          convert_human("#{rel}:#{n + 1}", m[1].to_s, "Devise is gone: this is Rusp's authentication now (app/controllers/concerns/authentication.rb, the sessions, registrations and passwords controllers)")
        elsif (m = code.match(/\b((?:edit|cancel)_user_registration|edit_user_password|\w*user_(?:confirmation|unlock|omniauth_\w+))_(?:path|url)\b/))
          convert_human("#{rel}:#{n + 1}", m[0].to_s, "Rusp's authentication has no such page: link to one it has (rusp routes) or write it")
        end
      end
    end
  end

  # `before_action :configure_permitted_parameters, if: :devise_controller?`
  # and the method: commented out (its sign-up keys are the registrations
  # controller's now).
  #: (String) -> String
  def self.convert_devise_sanitizer(src)
    lines = src.lines
    out = [""].first(0)
    skip_to = -1
    ind = ""
    lines.each_with_index do |l, i|
      if i <= skip_to
        out << (l.strip.empty? ? l : ind + "# " + l.delete_prefix(ind))
        next
      end
      if l.match?(/\A\s*before_action\s+:configure_permitted_parameters\b/)
        out << l.sub(/\A(\s*)/) { "#{$1}# rusp convert: Devise's permitted parameters (sign-up keys: RegistrationsController)\n#{$1}# " }
        next
      end
      if (m = l.match(/\A(\s*)def\s+configure_permitted_parameters\b/))
        ind = m[1].to_s
        k = i + 1
        k += 1 while k < lines.size && !lines[k].match?(/\A#{ind}end\b/)
        skip_to = k
        out << "#{ind}# rusp convert: Devise's permitted parameters (sign-up keys: RegistrationsController)\n"
        out << ind + "# " + l.delete_prefix(ind)
        next
      end
      out << l
    end
    out.join
  end

  # Devise's test helpers -> SignInHelpers (a session row and its signed
  # cookie, as Rusp's authentication keeps them); fixtures' digests.
  #: (String) -> void
  def self.convert_devise_tests(dest)
    File.delete(File.join(dest, "test/integration/authentication_test.rb")) if File.exist?(File.join(dest, "test/integration/authentication_test.rb")) &&
                                                                              !File.exist?(File.join($cv_src, "test/integration/authentication_test.rb"))
    # (in test_helper.rb, or in a test class of its own)
    used = false
    Dir.glob(File.join(dest, "test/**/*.rb")).each do |f|
      s = File.read(f)
      t = s.gsub(/Devise::Test::(?:IntegrationHelpers|ControllerHelpers)/, "SignInHelpers")
      next if t == s
      used = true
      File.write(f, t)
      rel = f.delete_prefix(dest + "/")
      $cv_rewritten << [rel, "Devise::Test::IntegrationHelpers -> SignInHelpers (sign_in user, sign_out)"] unless rel == "test/test_helper.rb"
    end
    helper = File.join(dest, "test/test_helper.rb")
    if File.exist?(helper) && used
      t = File.read(helper)
      mod = <<~'RUBY'

        # Devise's sign_in / sign_out for tests, over Rusp's authentication
        # (rusp convert): a session row for the user and its signed cookie.
        module SignInHelpers
          def sign_in(user, scope: nil)
            s = Session.create!(user_id: user.id, token: SecureRandom.urlsafe_base64(32))
            set_signed_cookie(Authentication::SESSION_COOKIE, s.token.to_s)
          end

          def sign_out(user = nil)
            cookies.delete(Authentication::SESSION_COOKIE)
          end
        end
      RUBY
      last_req = t.lines.rindex { |l| l.match?(/\A\s*require(_relative)?\b/) }
      ls = t.lines
      ls.insert(last_req.nil? ? 0 : last_req + 1, mod)
      File.write(helper, ls.join)
      $cv_rewritten << ["test/test_helper.rb", "Devise::Test::IntegrationHelpers -> SignInHelpers (sign_in user, sign_out)"]
    end
    Dir.glob(File.join(dest, "test/fixtures/**/users.yml")).each do |f|
      s = File.read(f)
      t = s.gsub(/^(\s*)encrypted_password:/, "\\1password_digest:").gsub(/Devise::Encryptor\.digest\(\s*\w+\s*,\s*/, "BCrypt::Password.create(")
      next if t == s
      File.write(f, t)
      $cv_rewritten << [f.delete_prefix(dest + "/"), "encrypted_password -> password_digest (BCrypt::Password.create)"]
    end
  end

  # The app's own Devise pages that have Rusp counterparts, over Rusp's.
  DEVISE_VIEWS = [["sessions/new", "sessions/new"], ["registrations/new", "registrations/new"], ["passwords/new", "passwords/new"]]

  # Devise's scoped path helpers -> the routes Rusp's authentication draws.
  DEVISE_VIEW_PATHS = [["new_session_path", "new_user_session_path"], ["session_path", "user_session_path"],
                       ["destroy_session_path", "destroy_user_session_path"], ["new_registration_path", "new_user_registration_path"],
                       ["registration_path", "user_registration_path"], ["new_password_path", "new_user_password_path"],
                       ["password_path", "user_password_path"], ["new_confirmation_path", "new_confirmation_path"]]

  # The app's customized Devise views (app/views/devise) carried over Rusp's
  # sign-in, sign-up and forgot-password pages, with Devise's names mapped:
  # resource -> @user, resource_name -> :user, session_path(resource_name)
  # -> user_session_path, devise_mapping.x? -> what the model has,
  # minimum_password_length -> Devise's setting; its shared partials come
  # along. A page that still names what has no counterpart (omniauth,
  # resource_class) keeps Rusp's. The rest of app/views/devise is left out.
  #: (String, Array[String], Hash[String, String]) -> void
  def self.convert_devise_views(dest, mods, cfg)
    root = File.join(dest, "app/views/devise")
    return unless Dir.exist?(root)
    kept = [""].first(0)
    Dir.glob(File.join(root, "shared/_*.erb")).sort.each do |f|
      t = convert_devise_view_text(File.read(f), mods, cfg)
      kept << "shared/" + File.basename(f) unless t.nil?
    end
    moved = [""].first(0)
    DEVISE_VIEWS.each do |v|
      f = Dir.glob(File.join(root, v[0] + ".html.erb")).first
      next if f.nil?
      t = convert_devise_view_text(File.read(f), mods, cfg)
      if t.nil?
        $cv_devise_notes << "app/views/devise/#{v[0]}.html.erb names what Rusp's authentication has no counterpart for (omniauth, resource_class): " \
                            "Rusp's page is used; carry the changes over by hand"
        next
      end
      File.write(File.join(dest, "app/views", v[1] + ".html.erb"), t)
      moved << v[0]
      $cv_rewritten << ["app/views/#{v[1]}.html.erb", "the app's Devise page (app/views/devise/#{v[0]}), Devise's names mapped"]
    end
    # the shared partials the carried pages render stay where they render them
    keep = moved.empty? ? [""].first(0) : kept
    tmp = File.join(dest, "app/views/.devise-shared")
    mkdir_p(tmp) unless keep.empty?
    keep.each do |k|
      File.write(File.join(tmp, File.basename(k)), convert_devise_view_text(File.read(File.join(root, k)), mods, cfg).to_s)
    end
    rest = Dir.glob(File.join(root, "**/*.erb")).map { |f| f.delete_prefix(root + "/") }.sort - moved.map { |m| m + ".html.erb" } - keep
    convert_rm_rf(root)
    unless keep.empty?
      mkdir_p(File.join(root, "shared"))
      keep.each { |k| File.rename(File.join(tmp, File.basename(k)), File.join(root, k)) }
      convert_rm_rf(tmp)
    end
    rest.each { |r| $cv_left << ["app/views/devise/#{r}", "a Devise page Rusp's authentication has none of (or its own mail): Rusp's is used"] }
    unless rest.empty?
      $cv_devise_notes << "#{rest.size} of the app's Devise views have no Rusp page to carry them to (#{rest.first(4).join(", ")}#{rest.size > 4 ? ", ..." : ""}): " \
                          "Rusp's pages and mail are used"
    end
  end

  # A Devise view's text with Devise's names mapped, or nil when it names
  # what has no counterpart.
  #: (String, Array[String], Hash[String, String]) -> String?
  def self.convert_devise_view_text(src, mods, cfg)
    t = src.dup
    DEVISE_VIEW_PATHS.each { |p| t = t.gsub(/\b#{p[0]}\(\s*resource_name\s*\)/, p[1]) }
    t = t.gsub(/\bconfirmation_path\(\s*resource_name\s*\)/, "\"/confirmations\"")
    # pages Rusp's authentication has none of, behind a devise_mapping test
    # that is false now (lockable): never shown
    t = t.gsub(/\b(?:new_unlock|unlock)_path\(\s*resource_name\s*\)/, "\"#\"")
    t = t.gsub(/\bdevise_mapping\.(\w+)\?/) do
      m = $1.to_s
      on = m == "registerable" || m == "recoverable" || m == "rememberable" || m == "confirmable"
      (mods.include?(m) && on).to_s
    end
    t = t.gsub(/@?minimum_password_length\b/, cfg["password_min"].to_s)
    t = t.gsub(/\bDevise\.password_length\.min\b/, cfg["password_min"].to_s).gsub(/\bDevise\.password_length\.max\b/, "128")
    t = convert_devise_drop_false(t)
    t = t.gsub(/(?<![\w@.:])resource_name\b/, ":user")
    t = t.gsub(/(?<![\w@.:])resource(?![\w:?!])/, "@user")
    return nil if t.match?(/\b(resource_class|omniauth\w*|Devise\b|devise_mapping|resource_name|\w+_path\(\s*:user\s*[,)])/)
    t
  end

  # `<% if false %> ... <% end %>` (and `if false && ...`): what a
  # devise_mapping test that is false now guards (omniauth links) goes.
  #: (String) -> String
  def self.convert_devise_drop_false(src)
    tags = src.to_enum(:scan, /<%-?(.*?)-?%>/m).map { Regexp.last_match }
    i = 0
    while i < tags.size
      m = tags[i]
      if m[1].to_s.strip.match?(/\Aif\s+false(\s*&&.*)?\z/)
        depth = 0
        j = i + 1
        while j < tags.size
          c = tags[j][1].to_s.strip
          if c == "end"
            break if depth == 0
            depth -= 1
          elsif c.match?(/\A(if|unless|case|while|until)\b/) || c.match?(/\bdo(\s*\|[^|]*\|)?\z/)
            depth += 1
          end
          j += 1
        end
        return src if j >= tags.size
        return convert_devise_drop_false(src[0, m.begin(0)].to_s + src[tags[j].end(0)..].to_s)
      end
      i += 1
    end
    src
  end

  # Devise's own files: its views, initializer, locale, and controllers
  # that subclass its controllers.
  #: (String, String) -> void
  def self.convert_devise_leave_out(src, dest)
    gone = [""].first(0)
    gone << "config/initializers/devise.rb" if File.exist?(File.join(dest, "config/initializers/devise.rb"))
    Dir.glob(File.join(dest, "config/locales/devise*.yml")).each { |f| gone << f.delete_prefix(dest + "/") }
    Dir.glob(File.join(dest, "app/controllers/**/*_controller.rb")).each do |f|
      gone << f.delete_prefix(dest + "/") if File.read(f).match?(/^\s*class\s+[\w:]+\s*<\s*Devise::\w+Controller\b/)
    end
    gone.each do |rel|
      convert_rm_rf(File.join(dest, rel))
      $cv_left << [rel, "Devise's: Rusp's authentication took its place"]
      if rel.start_with?("app/controllers/")
        $cv_devise_notes << "#{rel} subclassed a Devise controller and was left out: carry what it changed over to Rusp's " \
                            "sessions, registrations or passwords controller"
      end
    end
  end
end
