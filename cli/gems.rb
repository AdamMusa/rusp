# Gems: a Gemfile in the app. Rusp supports a gem only if Spinel can
# compile it into the binary; every other gem is refused.
#
#   rusp gems:check      resolve the Gemfile, scan each gem, ask Spinel (a cached probe)
#   rusp build           stops on the same refusals; maps Spinel's refusals to gems
#   rusp build --report  code size per gem, integration, core and app
#
# Two kinds of gem, one report:
# - a first-party gem, `gem "rusp_<name>"`, is an integration (an
#   integration.rusp directory, cli/integrations.rb): naming it in the
#   Gemfile turns the integration on (integrations_used asks
#   gems_forced_integration?), and its manifest loads it;
# - a third-party gem is resolved from vendor/gems or the local RubyGems
#   install and compiled in as pure Ruby, as below.
#
# How a gem reaches the program: each resolved gem's require_paths (lib/)
# become Spinel `-I` roots (spinel_compile), so `require "rainbow"` in app
# code resolves at compile time and the gem's Ruby is compiled with the app.
# The Gemfile's own gems (of the build's groups) are also required by the generated
# manifest (Bundler.require's job; `require: false` opts out).
#
# Nothing is fetched: no `gem install`, no `bundle install`. A gem that is
# not installed is reported with the command that would install it.
#
# The compatibility check reads the gem's Ruby (the files its entry file
# reaches through literal requires) for the constructs Spinel refuses
# (eval of a String, ObjectSpace, binding, ...) or may not follow
# (method_missing, computed send/define_method/require). It is a heuristic:
# Spinel itself is the final word, and its refusal lines name file:line.
module RuspCLI
  # One `gem` line of the Gemfile.
  class GemDecl
    attr_accessor :name, :reqs, :path, :groups, :autoreq, :note, :line

    def initialize(name)
      @name = name
      @reqs = ""         # "~> 1.2, >= 1.2.1" ("" = any version)
      @path = ""         # path: option (absolute once parsed)
      @groups = [""].first(0)
      @autoreq = ""      # "" = the gem's own name, "-" = require: false
      @note = ""         # an option Rusp does not support (git:, github:, ...)
      @line = 0
    end
  end

  # A resolved gem.
  class GemFound
    attr_accessor :name, :version, :dir, :origin, :spec, :require_paths, :deps, :cext,
                  :groups, :wanted_by, :autoreq, :bundled, :refused, :checks, :files, :paths, :probe, :spinel, :integration,
                  :cext_dir, :cext_links, :lowered_dir

    def initialize(name)
      @name = name
      @version = ""
      @dir = ""
      @origin = ""       # "vendor/gems", "path", "RubyGems", "Spinel"
      @spec = ""         # the gemspec file read ("" if none)
      @require_paths = [""].first(0)
      @deps = [["", ""]].first(0) # [name, requirement]
      @cext = ""         # why it is a C extension ("" = pure Ruby)
      @groups = ""       # "default", "development, test", ...
      @wanted_by = ""    # "Gemfile" or the gem that depends on it
      @autoreq = ""
      @bundled = false   # provided by Spinel's own packages: no -I
      @refused = [""].first(0) # "file:line  what"
      @checks = [""].first(0)
      @files = 0
      @paths = [""].first(0)  # the gem's files the check reached (instrumented for telemetry)
      @probe = ""             # Spinel's verdict: "" (not probed), "ok", "refused"
      @spinel = [""].first(0) # Spinel's refusals: "file:line  message"
      @integration = ""       # a first-party gem: the integration it is (cli/integrations.rb)
      @cext_dir = ""          # a C extension Spinel's C-extension layer compiled: its declarations' directory (an -I root)
      @cext_links = [""].first(0) # ...and its archives, linked into the program
      @lowered_dir = ""       # the build's copy of its require paths, lowered (cli/lowering.rb)
    end
  end

  # The gems whose job Rusp already does (docs/feature-matrix.md). Shown
  # for a refused gem (C extensions) and as a note for a pure-Ruby one.
  GEM_ALTERNATIVES = {
    "pg" => "add gem \"rusp_pg\": Rusp's PostgreSQL adapter (its own wire-protocol client), `adapter: postgresql` in config/database.yml",
    "mysql2" => "add gem \"rusp_mysql\": Rusp's MySQL adapter (its own client), `adapter: mysql2` in config/database.yml",
    "trilogy" => "add gem \"rusp_mysql\": Rusp's MySQL adapter (its own client), `adapter: trilogy` or `mysql2` in config/database.yml",
    "sqlite3" => "add gem \"rusp_sqlite\": Rusp's SQLite adapter (the vendored SQLite, linked into the binary)",
    "activerecord" => "the data layer is built in: Rusp::Record (docs/data-layer.md)",
    "rails" => "Rusp is the framework itself",
    "railties" => "Rusp is the framework itself (the rusp command)",
    "actionpack" => "controllers, routing and views are Rusp's own",
    "actionview" => "views, helpers and forms are Rusp's own",
    "activesupport" => "Rusp's core extensions (blank?, present?, 5.minutes) are compiled in when used",
    "actioncable" => "WebSockets are built in (channels, cross-worker broadcasts)",
    "anycable" => "WebSockets are built in (`cable` routes, Rusp.cable_adapter :database across servers)",
    "actionmailer" => "mailers are built in (Rusp::Mailer, previews, deliver_later)",
    "mail" => "mail is built in (Rusp::Mailer; inbound with Rusp::Mailbox)",
    "activejob" => "jobs are built in (durable queue in the app's database)",
    "activestorage" => "uploads and attachments are built in (Rusp::Storage, S3)",
    "nokogiri" => "no HTML/XML DOM in Rusp: Rusp::RichText.sanitize sanitizes HTML, and Spinel bundles REXML (require \"rexml/document\") for XML",
    "bcrypt" => "has_secure_password is built in (Rusp's own bcrypt, lib/rusp/crypto/bcrypt.rb)",
    "bcrypt_pbkdf" => "has_secure_password is built in (bcrypt); there is no ssh key support",
    "puma" => "the HTTP server is Rusp's own (event loop, workers, TLS): bin/<app> is the server",
    "falcon" => "the HTTP server is Rusp's own: bin/<app> is the server",
    "unicorn" => "the HTTP server is Rusp's own: bin/<app> is the server",
    "thin" => "the HTTP server is Rusp's own: bin/<app> is the server",
    "webrick" => "the HTTP server is Rusp's own: bin/<app> is the server",
    "rack" => "requests go through Rusp's own server and middleware (Rusp.use)",
    "rackup" => "bin/<app> is the server",
    "nio4r" => "the event loop is Rusp's own (kqueue/epoll)",
    "websocket-driver" => "WebSockets are built in",
    "json" => "JSON is built in (render json:, to_json, JSON.parse); Spinel provides `require \"json\"`",
    "oj" => "JSON is built in (render json:, to_json, JSON.parse)",
    "multi_json" => "JSON is built in (render json:, to_json, JSON.parse)",
    "redis" => "no Redis needed: cache, jobs, rate limits and cable broadcasts use shared memory or the app's database",
    "redis-client" => "no Redis needed: cache, jobs and cable broadcasts are built in",
    "hiredis" => "no Redis needed: cache, jobs and cable broadcasts are built in",
    "sidekiq" => "jobs are built in (Rusp jobs: queues, retries, cron, unique jobs, batches)",
    "resque" => "jobs are built in (Rusp jobs)",
    "good_job" => "jobs are built in (Rusp jobs)",
    "delayed_job" => "jobs are built in (Rusp jobs)",
    "solid_queue" => "jobs are built in (Rusp jobs, in the app's database)",
    "solid_cache" => "the cache is built in (memory or SQLite)",
    "solid_cable" => "cable broadcasts across servers are built in (Rusp.cable_adapter :database)",
    "mission_control-jobs" => "the jobs dashboard is built in (/rusp/dashboard)",
    "devise" => "authentication is built in: rusp generate authentication",
    "warden" => "authentication is built in: rusp generate authentication",
    "rodauth-rails" => "authentication is built in: rusp generate authentication",
    "omniauth" => "OAuth sign-in is built in: rusp generate oauth github google",
    "omniauth-oauth2" => "OAuth sign-in is built in: rusp generate oauth",
    "omniauth-google-oauth2" => "OAuth sign-in is built in: rusp generate oauth google",
    "rotp" => "TOTP two-factor is built in (Rusp::TOTP; rusp generate authentication)",
    "devise-two-factor" => "TOTP two-factor is built in (rusp generate authentication)",
    "rqrcode" => "QR codes are built in (Rusp's qr_code service)",
    "jwt" => "API tokens are built in (has_api_tokens, abilities, expiry)",
    "pundit" => "authorization policies are built in: rusp generate policy",
    "cancancan" => "authorization policies are built in: rusp generate policy",
    "action_policy" => "authorization policies are built in: rusp generate policy",
    "image_processing" => "image variants are built in (vips/ImageMagick/sips through the command line)",
    "mini_magick" => "image variants are built in",
    "ruby-vips" => "image variants are built in",
    "aws-sdk-s3" => "the S3 service is built in (SigV4 over Rusp's HTTP/TLS; R2 and MinIO by endpoint)",
    "kaminari" => "pagination is built in (page/per, paginate, the view helper)",
    "pagy" => "pagination is built in (page/per, paginate, the view helper)",
    "will_paginate" => "pagination is built in",
    "pg_search" => "full-text search is built in (searchable/search)",
    "ransack" => "filters and search are built in (scopes, searchable)",
    "discard" => "soft deletes are built in (soft_deletes)",
    "paranoia" => "soft deletes are built in (soft_deletes)",
    "jbuilder" => "Jbuilder templates are built in: rusp build compiles app/views/**/*.json.jbuilder (or render json:, Rusp::Resource)",
    "active_model_serializers" => "JSON serializers are built in (Rusp::Resource)",
    "blueprinter" => "JSON serializers are built in (Rusp::Resource)",
    "rack-cors" => "CORS is built in (Rusp.cors)",
    "rack-attack" => "rate limiting is built in (rate_limit)",
    "dotenv" => ".env is loaded at boot in development (docs/tooling.md)",
    "dotenv-rails" => ".env is loaded at boot in development (docs/tooling.md)",
    "factory_bot" => "factories are built in (Rusp.factory; rusp test reads spec/factories' FactoryBot.define blocks too)",
    "factory_bot_rails" => "factories are built in (test/factories.rb)",
    "capybara" => "system tests are built in (Rusp::SystemTest, no browser)",
    "minitest" => "tests are built in: rusp test",
    "rspec-rails" => "rusp test runs spec/ with the installed rspec gems; what rspec-rails adds (request specs, its matchers) comes from Rusp",
    "rspec" => "rusp test runs spec/ with the installed rspec-core, rspec-expectations and rspec-mocks",
    "shoulda-matchers" => "rusp test provides its common matchers to spec/ (validate_presence_of, validate_inclusion_of, validate_uniqueness_of, belong_to, have_many, ...)",
    "flipper" => "feature flags are built in (Rusp.feature, rusp features)",
    "turbo-rails" => "Turbo is vendored and built in",
    "stimulus-rails" => "import maps and JavaScript assets are built in",
    "importmap-rails" => "import maps are built in (config/importmap.rb)",
    "propshaft" => "the asset pipeline is built in (fingerprinted, embedded in the binary)",
    "sprockets" => "the asset pipeline is built in",
    "view_component" => "components with slots are built in (rusp generate component)",
    "lograge" => "request logs are built in (RUSP_LOG_FORMAT=json)",
    "rack-mini-profiler" => "telemetry and the live dashboard are built in",
    "bootsnap" => "not needed: the app is compiled",
    "spring" => "not needed: rusp server runs the app on Fluxpinel and reloads on save",
    "listen" => "not needed: rusp server runs the app on Fluxpinel and reloads on save",
    "tzinfo" => "time zones for the scheduler are built in",
    "ffi" => "Spinel bundles the ffi gem's API (packages/ffi); Rusp's own C glue uses Spinel's FFI",
    "msgpack" => "no MessagePack in Rusp; JSON and Marshal-free sessions are built in",
    "i18n" => "i18n is built in (config/locales/*.yml, t, l)",
    "rails-i18n" => "i18n is built in (config/locales/*.yml)",
    "kamal" => "a deploy tool, not app code: keep it in the :development group (docs/deploy.md)"
  }

  # Gem names Spinel provides as its own library (the bundled packages and
  # the runtime's features): their `require` already resolves, so the
  # installed gem is not put on the -I path (it would shadow Spinel's).
  GEMS_SPINEL_PROVIDED = %w[english io-console io-nonblock io-wait net-http net-smtp net-protocol monitor socket stringio strscan json time]

  # ...of which these are Rusp's own (lib/rusp/stdlib, ahead of Spinel's
  # packages on the build's feature path: cli/rusp.rb, stdlib_root).
  GEMS_RUSP_STDLIB = %w[base64 securerandom digest]

  # Gems whose API Rusp itself provides. A gem that depends on one (an
  # engine's gemspec naming railties or activesupport) resolves against
  # Rusp's implementation of that API: nothing of the named gem is
  # resolved, scanned or compiled, and its own dependencies (concurrent-ruby,
  # zeitwerk, rack, ...) are not pulled in. The dependent gem's
  # `require "rails"`, `require "active_support/..."` and the constants and
  # hooks it uses come from lib/rusp/provided (a feature root of such a
  # build only), plus a one-line file for each other feature of those
  # libraries the gem requires (gems_provided_stubs). An app whose gems name
  # none of them never loads any of it.
  GEMS_RUSP_PROVIDED = [
    ["rails", "the framework API gems call is Rusp's (lib/rusp/provided)"],
    ["railties", "Rails::Railtie / Rails::Engine (initializers run at boot), Rails.application, Rails.env, Rails.root (lib/rusp/provided/rails.rb)"],
    ["activesupport", "ActiveSupport::Concern, on_load hooks, Deprecation, Notifications, OrderedOptions, inflections and the core extensions gems call (lib/rusp/provided/active_support.rb)"],
    ["actionpack", "ActionController::Base is Rusp::Controller; ActionDispatch's request and response names (lib/rusp/provided/action_controller.rb)"],
    ["actionview", "ActionView::Base and the helpers' names are Rusp's views (lib/rusp/provided/action_view.rb)"],
    ["activemodel", "ActiveModel's names are Rusp's validations and model names (lib/rusp/record/active_record.rb)"],
    ["activerecord", "ActiveRecord::Base is Rusp::Record (lib/rusp/provided/active_record.rb)"],
    ["activejob", "ActiveJob::Base is Rusp::Job"],
    ["actionmailer", "ActionMailer::Base is Rusp::Mailer"],
    ["actioncable", "ActionCable's channel and connection classes are Rusp's"],
    ["activestorage", "attachments are Rusp's storage"],
    ["actiontext", "rich text is Rusp::RichText"],
    ["actionmailbox", "inbound mail is Rusp::Mailbox"],
    ["zeitwerk", "a gem's loader is resolved at build time into requires of its files (cli/lowering.rb, lib/rusp/provided/zeitwerk.rb)"],
    ["rack", "Rack::Request, Rack::Response, Rack::Utils for the middleware chain Rusp compiles (lib/rusp/provided/rack.rb, cli/rack.rb)"],
    ["bcrypt", "BCrypt::Password and BCrypt::Engine, compatible with bcrypt-ruby 3.1 (lib/rusp/provided/bcrypt.rb over Rusp's own bcrypt): no C-extension build"]
  ]

  # The version of that API Rusp answers a gemspec's requirement with
  # (`railties >= 7.0` is met; `< 7` is a conflict).
  GEMS_RUSP_API_VERSION = "8.1.4"
  # ...and of Zeitwerk's loader API.
  GEMS_RUSP_ZEITWERK_VERSION = "2.7.0"
  # ...and of Rack's.
  GEMS_RUSP_RACK_VERSION = "3.1.0"
  # ...and of bcrypt-ruby's.
  GEMS_RUSP_BCRYPT_VERSION = "3.1.22"

  # The libraries whose features lib/rusp/provided stands for: a gem's
  # `require "action_dispatch/..."` of a file it does not hold resolves there.
  GEMS_PROVIDED_FEATURES = %w[rack zeitwerk bcrypt rails active_support action_controller action_dispatch action_view abstract_controller
                              active_record active_model active_job action_mailer action_cable active_storage action_text action_mailbox]

  # The hooks Ruby calls on a mixin or a subclass: a `base.include M` in
  # one is placed by Spinel where the hook fires (no scan refusal).
  GEMS_MIXIN_HOOKS = %w[included extended inherited prepended append_features prepend_features]

  # Gems Rusp stands in for itself: the line is accepted (the new-app
  # Gemfile has it) and nothing of the gem is resolved or compiled. The real
  # minitest finds tests by reflection Spinel does not compile
  # (docs/tooling.md, Testing your app).
  GEMS_RUSP_OWN = [["minitest", "rusp test runs Minitest tests with Rusp's own runner (Minitest::Test, ActiveSupport::TestCase, test \"...\" do, setup/teardown, the assert_*/refute_* set); the gem itself is not compiled"]]

  # Rusp's database adapters as first-party gems: [adapter family of
  # config/database.yml, gem]. Only the adapters an app's Gemfile names are
  # compiled into its binary (RUSP_DB_ADAPTERS adds others for a build).
  ADAPTER_GEMS = [["sqlite3", "rusp_sqlite"], ["postgresql", "rusp_pg"], ["mysql2", "rusp_mysql"]]

  # The database driver gems an existing app's Gemfile names, and the Rusp
  # gem that takes each one's place (`rusp gems:check --fix`, and the
  # conversion of an existing app, rewrite the line).
  DRIVER_GEMS = [["sqlite3", "rusp_sqlite"], ["pg", "rusp_pg"], ["mysql2", "rusp_mysql"], ["trilogy", "rusp_mysql"]]

  # The development gems an existing app's Gemfile names, and the Rusp
  # development gem that does that job (`rusp gems:check --fix`, and the
  # conversion of an existing app, rewrite the line in place, in its group;
  # "": nothing needs to, and the line goes).
  DEV_GEMS = [["rubocop", "rusp_linter"], ["rubocop-rails", "rusp_linter"], ["rubocop-rails-omakase", "rusp_linter"],
              ["rubocop-performance", "rusp_linter"], ["rubocop-minitest", "rusp_linter"], ["rubocop-rspec", "rusp_linter"],
              ["standard", "rusp_linter"], ["brakeman", "rusp_linter"], ["web-console", "rusp_console"],
              ["listen", ""], ["spring", ""], ["spring-watcher-listen", ""]]

  # The development group `rusp new` writes: the development gems.
  NEW_APP_DEV_GROUP = "\ngroup :development do\n  gem \"rusp_linter\"\n  gem \"rusp_console\"\n  gem \"rusp_lsp\"\nend\n" \
                      "\ngroup :test do\n  gem \"minitest\" # provided by Rusp: rusp test runs Minitest tests\nend\n"

  # Gems that are C extensions (C written against CRuby's C API): refused
  # by name even when no copy is installed here, with the built-in
  # alternative, instead of an install hint for a gem that would be refused.
  GEMS_KNOWN_CEXT = %w[sqlite3 pg mysql2 trilogy nokogiri bcrypt puma nio4r msgpack oj hiredis ffi-yajl unf_ext]

  $rusp_cli_gem_dirs = [""].first(0)
  $rusp_cli_gem_rubygems = [""].first(0)
  $rusp_cli_gem_rubygems_read = false
  $rusp_cli_gem_found = [GemFound.new("")].first(0) # the build's gems (refusals are mapped back to them)
  $rusp_cli_spinel_extra = [""].first(0)              # extra Spinel flags (--profile for rusp build --report)
  $rusp_cli_folded = [""].first(0)                     # the RUSP_* parts the last build left out (spinel_compile)
  $rusp_cli_jobs = ""                                  # --jobs for this compile when RUSP_BUILD_JOBS is unset ("": one unit)
  $rusp_cli_spinel_rev = ""
  $rusp_cli_rusp_print = ""
  $rusp_cli_forced_int = [""].first(0) # integrations the Gemfile names (gem "rusp_<name>")
  $rusp_cli_forced_set = false
  $rusp_cli_gem_tm = false              # per-gem telemetry wanted by this build
  $rusp_cli_provided_boot = false       # a gem resolved against Rusp's provided API: Rails.rusp_boot after the initializers

  # The -I roots of the resolved gems (websockets_used?'s load graph).
  #: () -> Array[String]
  def self.gems_include_roots
    out = [""].first(0)
    $rusp_cli_gem_dirs.each do |d|
      out << "-I"
      out << d
    end
    out << "-I" << File.join(RUSP_HOME, "lib") if $rusp_cli_tool_lib == true # Rusp's tool gems require its core by name (cli/modules.rb)
    out
  end

  # Spinel flags of a compile (spinel_compile): the -I roots, plus -c for a
  # gem probe (C only: Spinel's analysis is where refusals are) and the
  # extra flags of a report build.
  #: () -> Array[String]
  def self.gems_include_args
    out = gems_include_roots
    out << "-c" if ENV["RUSP_GEMS_PROBE"] == "1"
    $rusp_cli_cext_links.each { |a| out << "--link" << a } unless ENV["RUSP_GEMS_PROBE"] == "1"
    $rusp_cli_spinel_extra.each { |a| out << a }
    out
  end

  # ---- Gemfile -------------------------------------------------------------------

  # Splits "a, b(1, 2), [c, d]" at its top-level commas (quotes and brackets skipped).
  #: (String) -> Array[String]
  def self.gems_split_args(s)
    out = [""].first(0)
    cur = +""
    depth = 0
    quote = ""
    i = 0
    while i < s.length
      ch = s[i].to_s
      if !quote.empty?
        cur << ch
        quote = "" if ch == quote
      elsif ch == "\"" || ch == "'"
        quote = ch
        cur << ch
      elsif ch == "(" || ch == "[" || ch == "{"
        depth += 1
        cur << ch
      elsif ch == ")" || ch == "]" || ch == "}"
        depth -= 1
        cur << ch
      elsif ch == "," && depth == 0
        out << cur.strip
        cur = +""
      else
        cur << ch
      end
      i += 1
    end
    out << cur.strip unless cur.strip.empty?
    out
  end

  # :test, "test", [:development, :test] -> ["test"] / ["development", "test"]
  #: (String) -> Array[String]
  def self.gems_symbols(s)
    out = [""].first(0)
    s.scan(/:(\w+)|["'](\w+)["']/).each do |m|
      v = m[0].to_s
      v = m[1].to_s if v.empty?
      out << v unless v.empty?
    end
    out
  end

  # A string literal's contents ("" if s is not one).
  #: (String) -> String
  def self.gems_string_literal(s)
    m = s.strip.match(/\A["']([^"']*)["']\z/)
    m ? m[1].to_s : ""
  end

  # The Gemfile's gem lines: `source`, `ruby`, `gem "name"`, versions,
  # `path:`, `require:`, `group:`/`groups:`, `group ... do ... end` and
  # `path "dir" do ... end` blocks. Anything else that names a gem
  # (git:, github:, gemspec) is kept with a note: Rusp does not fetch.
  #: (String, String) -> Array[RuspCLI::GemDecl]
  def self.gems_parse_gemfile(src, base)
    decls = [GemDecl.new("")].first(0)
    frames = [["", ""]].first(0) # [kind, value]
    n = 0
    src.each_line do |raw|
      n += 1
      code = gen_strip_comment(raw.chomp).strip
      next if code.empty?
      if code == "end"
        frames.pop unless frames.empty?
        next
      end
      if (gm = code.match(/\Agroups?\s*\(?(.*?)\)?\s+do(\s*\|.*\|)?\z/))
        frames << ["group", gems_symbols(gm[1].to_s).join(",")]
        next
      end
      if (pm = code.match(/\Apath\s*\(?\s*["']([^"']+)["'].*\s+do(\s*\|.*\|)?\z/))
        frames << ["path", File.expand_path(pm[1].to_s, base)]
        next
      end
      if code.match?(/\s+do(\s*\|.*\|)?\z/)
        # platforms :ruby do, install_if -> { } do, source "..." do, git "..." do
        frames << [code.match?(/\A(git|github)\b/) ? "git" : "other", code]
        next
      end
      if code.match?(/\Agemspec\b/)
        d = GemDecl.new("")
        d.note = "`gemspec` is not supported: list the gems the app needs with `gem` lines"
        d.line = n
        decls << d
        next
      end
      m = code.match(/\Agem\s*\(?\s*(.*?)\)?\z/)
      next if m.nil?
      args = gems_split_args(m[1].to_s)
      next if args.empty?
      name = gems_string_literal(args[0].to_s)
      next if name.empty?
      d = GemDecl.new(name)
      d.line = n
      reqs = [""].first(0)
      args[1..].to_a.each do |a|
        lit = gems_string_literal(a)
        if !lit.empty?
          reqs << lit
          next
        end
        km = a.match(/\A:?(\w+)\s*(?::|=>)\s*(.*)\z/m)
        next if km.nil?
        key = km[1].to_s
        val = km[2].to_s.strip
        case key
        when "path"
          d.path = File.expand_path(gems_string_literal(val), base)
        when "group", "groups"
          gems_symbols(val).each { |g| d.groups << g }
        when "require"
          if val == "false" || val == "nil"
            d.autoreq = "-"
          else
            r = gems_string_literal(val)
            r = gems_symbols(val).first.to_s if r.empty?
            d.autoreq = r
          end
        when "git", "github", "gitlab", "bitbucket", "branch", "ref", "tag", "submodules"
          d.note = "`#{key}:` is not supported (Rusp never fetches): vendor the gem under vendor/gems/#{name}-VERSION or use `path:`" if d.note.empty?
        end
      end
      d.reqs = reqs.join(", ")
      frames.each do |f|
        case f[0]
        when "group"
          f[1].split(",").each { |g| d.groups << g unless d.groups.include?(g) }
        when "path"
          d.path = File.join(f[1], name) if d.path.empty?
        when "git"
          d.note = "a `git` block is not supported (Rusp never fetches): vendor the gem under vendor/gems/#{name}-VERSION" if d.note.empty?
        end
      end
      d.groups << "default" if d.groups.empty?
      decls << d
    end
    decls
  end

  # Gemfile.lock's specs: [name, version] (a platform suffix dropped).
  #: (String) -> Array[Array[String]]
  def self.gems_lockfile(path)
    out = [["", ""]].first(0)
    return out unless File.exist?(path)
    in_specs = false
    File.read(path).each_line do |line|
      l = line.chomp
      if l.match?(/\A\S/)
        in_specs = false
      elsif l.strip == "specs:"
        in_specs = true
      elsif in_specs && (m = l.match(/\A    ([\w.-]+) \(([^)]+)\)\z/))
        out << [m[1].to_s, gems_strip_platform(m[2].to_s)]
      end
    end
    out
  end

  # "1.19.7-arm64-darwin" -> "1.19.7"
  #: (String) -> String
  def self.gems_strip_platform(v)
    v.split("-").first.to_s
  end

  # ---- versions ------------------------------------------------------------------

  # <=> of two versions: numeric segments as numbers, a letter segment
  # (a prerelease: "rc1") below any number.
  #: (String, String) -> Integer
  def self.gems_vcmp(a, b)
    x = a.split(".")
    y = b.split(".")
    n = x.length > y.length ? x.length : y.length
    i = 0
    while i < n
      p = x[i].to_s
      q = y[i].to_s
      p = "0" if p.empty?
      q = "0" if q.empty?
      pn = p.match?(/\A\d+\z/)
      qn = q.match?(/\A\d+\z/)
      if pn && qn
        return -1 if p.to_i < q.to_i
        return 1 if p.to_i > q.to_i
      elsif pn
        return 1
      elsif qn
        return -1
      else
        return -1 if p < q
        return 1 if p > q
      end
      i += 1
    end
    0
  end

  # "~> 1.2" -> "2" (the first version it excludes)
  #: (String) -> String
  def self.gems_bump(v)
    segs = v.split(".").reject { |s| !s.match?(/\A\d+\z/) }
    segs.pop if segs.length > 1
    segs[segs.length - 1] = (segs.last.to_s.to_i + 1).to_s unless segs.empty?
    segs.join(".")
  end

  # Does version v satisfy every requirement of "~> 1.2, >= 1.2.1"?
  # Prereleases ("2.0.rc1") only when a requirement names one.
  #: (String, String) -> bool
  def self.gems_satisfies?(v, reqs)
    pre = v.match?(/[a-zA-Z]/)
    named_pre = false
    reqs.split(",").each do |r0|
      r = r0.strip
      next if r.empty?
      m = r.match(/\A(~>|>=|<=|!=|=|>|<)?\s*(\S+)\z/)
      return false if m.nil?
      op = m[1].to_s
      want = m[2].to_s
      named_pre = true if want.match?(/[a-zA-Z]/)
      c = gems_vcmp(v, want)
      ok = case op
           when "", "=" then c == 0
           when "!=" then c != 0
           when ">=" then c >= 0
           when ">" then c > 0
           when "<=" then c <= 0
           when "<" then c < 0
           else c >= 0 && gems_vcmp(v, gems_bump(want)) < 0
           end
      return false unless ok
    end
    !pre || named_pre
  end

  # Rusp itself and its first-party gems are versioned with Rusp, so a
  # prerelease Rusp (0.1.0.alpha1) is theirs too: a line with no version
  # takes it, as `gem install rusp --pre` did. (Other gems: gems_satisfies?.)
  #: (String, String) -> bool
  def self.gems_first_party?(v, reqs)
    reqs.strip.empty? || gems_satisfies?(v, reqs)
  end

  # ---- where gems are --------------------------------------------------------------

  # The RubyGems directories: RUSP_GEM_PATH (File::PATH_SEPARATOR-separated:
  # ":", ";" on Windows; set it empty to use vendor/gems only), else this
  # Ruby's own Gem.path, read once.
  #: () -> Array[String]
  def self.gems_rubygems_dirs
    return $rusp_cli_gem_rubygems if $rusp_cli_gem_rubygems_read
    $rusp_cli_gem_rubygems_read = true
    env = ENV["RUSP_GEM_PATH"]
    dirs = env.nil? ? Gem.path : env.to_s.split(File::PATH_SEPARATOR)
    dirs.each do |d|
      $rusp_cli_gem_rubygems << d if !d.empty? && Dir.exist?(d) && !$rusp_cli_gem_rubygems.include?(d)
    end
    $rusp_cli_gem_rubygems
  end

  # A version from a gem directory without a version in its name: its
  # gemspec's `version = "x"`, else lib/**/version.rb's VERSION, else "0".
  #: (String) -> String
  def self.gems_dir_version(dir)
    Dir.glob(File.join(dir, "*.gemspec")).each do |f|
      m = File.read(f).match(/\.version\s*=\s*["']([^"']+)["']/)
      return m[1].to_s if m
    end
    Dir.glob(File.join(dir, "lib/**/version.rb")).each do |f|
      m = File.read(f).match(/VERSION\s*=\s*["']([^"']+)["']/)
      return m[1].to_s if m
    end
    "0"
  end

  # Installed copies of a gem: [version, dir, origin, gemspec file]: the
  # app's vendor/gems, then RubyGems. (A first-party gem, rusp_<name>, is
  # an integration: gems_integration_named.)
  #: (String, String) -> Array[Array[String]]
  def self.gems_candidates(name, root)
    out = [["", "", "", ""]].first(0)
    Dir.glob(File.join(root, "vendor/gems/*")).sort.each do |dir|
      next unless File.directory?(dir)
      base = File.basename(dir)
      if base == name
        spec = Dir.glob(File.join(dir, "*.gemspec")).first.to_s
        out << [gems_dir_version(dir), dir, "vendor/gems", spec]
      elsif base.start_with?(name + "-") && base[name.length + 1].to_s.match?(/\d/)
        spec = Dir.glob(File.join(dir, "*.gemspec")).first.to_s
        out << [gems_strip_platform(base[(name.length + 1)..].to_s), dir, "vendor/gems", spec]
      end
    end
    gems_rubygems_dirs.each do |gd|
      Dir.glob(File.join(gd, "specifications", name + "-*.gemspec")).sort.each do |spec|
        base = File.basename(spec, ".gemspec")
        rest = base[(name.length + 1)..].to_s
        next unless rest.match?(/\A\d/)
        dir = File.join(gd, "gems", base)
        next unless File.directory?(dir)
        out << [gems_strip_platform(rest), dir, "RubyGems", spec]
      end
    end
    out
  end

  # Fills require paths, runtime dependencies and C-extension facts from
  # the gemspec (RubyGems' normalized specifications/*.gemspec, or a
  # vendored gem's own .gemspec, read with regexps: nothing is evaluated).
  #: (RuspCLI::GemFound) -> void
  def self.gems_read_spec(g)
    src = g.spec.empty? || !File.exist?(g.spec) ? "" : File.read(g.spec)
    rp = src.match(/require_paths\s*=\s*\[([^\]]*)\]/)
    if rp
      rp[1].to_s.scan(/["']([^"']+)["']/).each { |x| g.require_paths << x[0].to_s }
    end
    g.require_paths << "lib" if g.require_paths.empty?
    ext = src.match(/\.extensions\s*=\s*\[([^\]]*)\]/)
    if ext && ext[1].to_s.match?(/["'][^"']+["']/)
      g.cext = "its gemspec declares a C extension (#{ext[1].to_s.scan(/["']([^"']+)["']/).map { |x| x[0].to_s }.join(", ")})"
    end
    seen = [""].first(0)
    src.each_line do |line|
      next if line.include?("development_dependency")
      m = line.chomp.match(/add_(?:runtime_)?dependency\s*\(?\s*(?:%q<([^>]+)>|["']([^"']+)["'])(.*)\z/)
      next if m.nil?
      dn = m[1].to_s
      dn = m[2].to_s if dn.empty?
      next if dn.empty? || seen.include?(dn)
      seen << dn
      reqs = m[3].to_s.scan(/["']([^"']+)["']/).map { |x| x[0].to_s }
      g.deps << [dn, reqs.join(", ")]
    end
    if g.cext.empty? && Dir.exist?(File.join(g.dir, "ext"))
      g.cext = "it has an ext/ directory (C sources)"
    end
    # an `extensions` entry that compiles nothing (a Rakefile that builds an
    # asset at install time, with no C under ext/): not a C extension
    if !g.cext.empty? && Dir.exist?(File.join(g.dir, "ext")) && Dir.glob(File.join(g.dir, "ext/**/*.{c,cc,cpp,cxx,h,rs}")).empty? &&
       Dir.glob(File.join(g.dir, "ext/**/extconf.rb")).empty?
      g.cext = ""
    end
    if g.cext.empty?
      g.require_paths.each do |p|
        %w[so bundle dll dylib].each do |x|
          bin = Dir.glob(File.join(g.dir, p, "**/*." + x)).first.to_s
          g.cext = "it ships a compiled library (#{bin.delete_prefix(g.dir + "/")})" if g.cext.empty? && !bin.empty?
        end
      end
    end
  end

  # A first-party gem's integration: the app's vendor/gems/rusp_<name>/
  # (with an integration.rusp) first, then the integrations Rusp finds
  # (RUSP_INTEGRATIONS_PATH, lib/rusp/integrations, gems/rusp_*).
  def self.gems_integration_named(n, root)
    Dir.glob(File.join(root, "vendor/gems/rusp_*", "integration.rusp")).sort.each do |f|
      it = Integration.new(File.dirname(f))
      return it if it.name == n
    end
    integrations.find { |x| x.name == n }
  end

  # First-party gems installed with RubyGems (DIR/gems/rusp_<name>-<version>/
  # with an integration.rusp): one directory per name, the copy whose version
  # is Rusp's own, else the newest.
  #: () -> Array[String]
  def self.gems_installed_first_party
    best = [["", "", ""]].first(0) # [name, version, dir]
    gems_rubygems_dirs.each do |gd|
      Dir.glob(File.join(gd, "gems", "rusp_*-*", "integration.rusp")).sort.each do |f|
        dir = File.dirname(f)
        m = File.basename(dir).match(/\A(rusp_\w+)-(\d[\w.]*)\z/)
        next if m.nil?
        n = m[1].to_s
        v = m[2].to_s
        i = best.index { |b| b[0] == n }
        if i.nil?
          best << [n, v, dir]
        elsif best[i][1] != RUSP_VERSION && (v == RUSP_VERSION || gems_vcmp(v, best[i][1].to_s) > 0)
          best[i] = [n, v, dir]
        end
      end
    end
    best.map { |b| b[2].to_s }
  end

  # Its version: the gemspec's beside the manifest, else Rusp's own
  # (an in-tree integration ships with the framework).
  #: (String) -> String
  def self.gems_integration_version(dir)
    v = Dir.glob(File.join(dir, "*.gemspec")).empty? ? "0" : gems_dir_version(dir)
    v == "0" ? RUSP_VERSION : v
  end

  # Does the Gemfile name integration n (gem "rusp_n")? Naming it turns it
  # on whatever the app's code says (integrations_used); set by
  # gems_prepare for a build, read from ./Gemfile otherwise (default and
  # :production groups).
  #: (String) -> bool
  def self.gems_forced_integration?(n)
    unless $rusp_cli_forced_set
      $rusp_cli_forced_set = true
      if File.exist?("Gemfile")
        gems_parse_gemfile(File.read("Gemfile"), Dir.pwd).each do |d|
          next unless d.groups.include?("default") || d.groups.include?("production")
          if d.name.start_with?("rusp_")
            $rusp_cli_forced_int << d.name.delete_prefix("rusp_")
          else
            pv = integration_providing(d.name)
            $rusp_cli_forced_int << pv.name unless pv.nil?
          end
        end
      end
    end
    $rusp_cli_forced_int.include?(n)
  end

  # `rusp integrations`' note for an integration the Gemfile names.
  #: (String) -> String
  def self.gems_integration_note(n)
    gems_forced_integration?(n) ? "  (Gemfile: gem \"rusp_#{n}\")" : ""
  end

  # Where a copy comes from, in the order resolution prefers them.
  #: (String) -> Integer
  def self.gems_origin_rank(origin)
    case origin
    when "vendor/gems" then 0
    when "Rusp" then 1
    else 2
    end
  end

  # ---- C extensions through Spinel's C-extension layer ------------------------------

  # A gem's C extension, compiled by Spinel's own C-extension layer (the one
  # that builds the sqlite3 and racc packages it ships): the extension's C
  # is compiled against the restricted CRuby C API Spinel implements, its
  # Init_ function is recorded, and the program links the result; the gem's
  # Ruby is compiled with the app as any gem's. The recipe is read from the
  # gem's extconf.rb, never run: create_makefile's feature, the C sources
  # beside it, its `$defs << "-D..."`, and the C libraries its
  # have_library / pkg_config calls name (found by pkg-config, else -l).
  # Built once per gem version and Spinel revision into the gems cache.
  # An extension that uses more of the C API than Spinel provides (or C++,
  # or assembly) stays refused, with the compiler's first complaint.
  #: (RuspCLI::GemFound) -> void
  def self.gems_cext_build(g)
    return if g.cext.empty? || g.dir.empty?
    tool = File.join(File.dirname(spinel_bin), "bin/spinel-cext-build")
    return unless File.executable?(tool)
    confs = Dir.glob(File.join(g.dir, "ext/**/extconf.rb")).sort
    return if confs.empty?
    key = "cext-#{g.name.gsub(/[^\w.-]/, "_")}-#{g.version}-" + Rusp::Digest::SHA256.hexdigest("cext 1\n#{g.dir}\n#{gems_toolchain_print}")[0, 16]
    dir = File.join(gems_cache_dir, key)
    verdict = File.join(dir, "verdict.txt")
    unless File.exist?(verdict)
      mkdir_p(dir)
      system("cp", "-R", File.join(g.dir, "ext"), dir)
      toml = +"[package]\nname = #{g.name.dump}\n"
      bad = ""
      confs.each do |ec|
        src = File.read(ec)
        rel = File.dirname(ec).delete_prefix(g.dir + "/")
        feature = src[/create_makefile\s*\(?\s*["']([^"']+)["']/, 1].to_s
        feature = File.basename(rel) if feature.empty?
        cs = Dir.glob(File.join(dir, rel, "**/*.c")).sort
        others = Dir.glob(File.join(dir, rel, "**/*.{cc,cpp,cxx,S,s,rs}"))
        bad = "its C extension has #{File.basename(others.first.to_s)}: Spinel's C-extension layer compiles C only" if bad.empty? && !others.empty? && others.any? { |o| !o.end_with?(".S") }
        init = ""
        cs.each { |c| init = File.binread(c)[/\bInit_(\w+)\s*\(/, 1].to_s if init.empty? }
        if cs.empty? || init.empty?
          bad = "-" # nothing Spinel could compile: the gem stays refused as a C extension
          next
        end
        defs = src.scan(/\$defs\s*<<\s*["'](-D[^"']+)["']/).map { |m| m[0].to_s }
        incs = ([File.join(dir, rel)] + Dir.glob(File.join(dir, rel, "**/")).map { |d| d.chomp("/") }).uniq.map { |d| "-I" + d }
        libs = src.scan(/(?:have_library|find_library|pkg_config)\s*\(?\s*["']([\w.+-]+)["']/).map { |m| m[0].to_s }.uniq
        toml << "\n[cext.#{init}]\ninit = \"Init_#{init}\"\nrequire = #{feature.dump}\n"
        toml << "sources = [#{cs.map { |c| c.dump }.join(", ")}]\n"
        toml << "cflags = [#{(incs + defs).map { |f| f.dump }.join(", ")}]\n"
        toml << "libs = [#{libs.map { |l| l.dump }.join(", ")}]\n"
      end
      out = ""
      if bad.empty?
        File.write(File.join(dir, "spin.toml"), toml)
        mkdir_p(File.join(dir, "build/cext"))
        out = capture([tool, "--bundle", dir, File.join(dir, "build/cext"), "cc"])
        File.write(File.join(dir, "cext-build.log"), out)
        archives = Dir.glob(File.join(dir, "build/cext/*.a")).reject { |a| a.end_with?("_mt.a") }.sort
        if archives.empty? || !File.exist?(File.join(dir, "build/cext/complete"))
          ls = out.lines.map { |l| l.strip }
          first = ls.find { |l| l.include?("error:") }.to_s
          first = ls.find { |l| l.start_with?("spin cext:") }.to_s if first.empty?
          bad = "Spinel's C-extension layer does not compile it yet: #{first.sub(/\Aspin cext: (cc: )?/, "").gsub(dir + "/", "")}"
        end
      end
      File.write(verdict, bad.empty? ? "ok\n" : "refused\t#{bad}\n")
    end
    v = File.read(verdict).chomp
    why = v.split("\t", 2)[1].to_s
    if v == "ok"
      g.cext = ""
      g.cext_dir = dir
      Dir.glob(File.join(dir, "build/cext/*.a")).reject { |a| a.end_with?("_mt.a") }.sort.each { |a| g.cext_links << a }
    elsif why != "-"
      g.cext = "#{g.cext}; #{why}"
    end
  end

  # The archives of the C extensions the build links (spinel_compile).
  $rusp_cli_cext_links = [""].first(0)
  # The settings objects' accessors for the names the app and these gems
  # use (cli/lowering.rb, lower_option_names).
  #: (Array[RuspCLI::GemFound], Array[String]) -> String
  def self.gems_options_code(found, app_files)
    files = app_files.dup
    found.each do |g|
      next if g.bundled || g.dir.empty?
      (g.paths.empty? ? g.require_paths.flat_map { |p| Dir.glob(File.join(g.dir, p, "**/*.rb")) } : g.paths).each { |f| files << f }
    end
    lower_options_code(lower_option_names(files))
  end

  # The app/ folders of the gems that are engines (a Rails::Engine
  # subclass in their lib/): their controllers, helpers, mailers, models and
  # views are the app's, through the app folders (app_roots, cli/rusp.rb).
  $rusp_cli_engine_app_roots = [""].first(0)
  $rusp_cli_engine_roots_dir = ""

  # The same, read early (before the build resolves the gems: the views
  # are compiled first) from the Gemfile's gems, their newest copy.
  #: (String) -> Array[String]
  def self.gems_engine_roots_of_gemfile(root)
    here = File.expand_path(root)
    return $rusp_cli_engine_app_roots if $rusp_cli_engine_roots_dir == here
    $rusp_cli_engine_roots_dir = here
    roots = [""].first(0)
    gemfile = File.join(root, "Gemfile")
    if File.exist?(gemfile)
      File.read(gemfile).scan(/^\s*gem\s+["']([\w.-]+)["']/).each do |m|
        cands = gems_candidates(m[0].to_s, root)
        next if cands.empty?
        best = cands[0]
        cands.each { |c| best = c if gems_vcmp(c[0].to_s, best[0].to_s) > 0 }
        dir = best[1].to_s
        app = File.join(dir, "app")
        next unless File.directory?(app)
        engine = Dir.glob(File.join(dir, "lib/**/*.rb")).any? { |f| File.read(f).match?(/<\s*(::)?Rails::Engine\b/) }
        roots << app if engine
      end
    end
    $rusp_cli_engine_app_roots = roots
  end

  #: (Array[RuspCLI::GemFound]) -> void
  def self.gems_engine_roots(found)
    roots = [""].first(0)
    found.each do |g|
      next if g.bundled || g.dir.empty?
      app = File.join(g.dir, "app")
      next unless File.directory?(app)
      engine = g.require_paths.any? do |p|
        Dir.glob(File.join(g.dir, p, "**/*.rb")).any? { |f| File.read(f).match?(/<\s*(::)?Rails::Engine\b/) }
      end
      roots << app if engine
    end
    $rusp_cli_engine_app_roots = roots
    $rusp_cli_engine_roots_dir = File.expand_path(".")
    $rusp_cli_app_roots_dir = "" # (app_roots read again, with these)
  end

  # Is this gem's API provided by Rusp (GEMS_RUSP_PROVIDED)?
  #: (String) -> bool
  def self.gems_rusp_provided?(name)
    GEMS_RUSP_PROVIDED.any? { |r| r[0] == name }
  end

  # ...against the framework's API (not only Zeitwerk's): the build then
  # loads `rails` ahead of the gems and runs Rails.rusp_boot.
  #: (Array[RuspCLI::GemFound]) -> bool
  def self.gems_rails_provided?(found)
    found.any? { |g| g.origin == "provided" && g.name != "zeitwerk" && g.name != "rack" && g.name != "bcrypt" }
  end

  # Does the build resolve a gem against Rusp's provided API?
  #: (Array[RuspCLI::GemFound]) -> bool
  def self.gems_provided_used?(found)
    found.any? { |g| g.origin == "provided" }
  end

  # Is this gem one of Spinel's own libraries?
  #: (String) -> bool
  def self.gems_spinel_provided?(name)
    return false if GEMS_KNOWN_CEXT.include?(name)
    return true if GEMS_SPINEL_PROVIDED.include?(name)
    Dir.exist?(File.join(File.dirname(spinel_bin), "packages", name))
  end

  # ---- resolution ----------------------------------------------------------------

  # Resolves the Gemfile's gems of the given groups ("*" = all) and their
  # runtime dependencies. Answers the gems found; problems (missing gems,
  # conflicts, unsupported options) go to `errors`, remarks to `notes`.
  #: (String, Array[RuspCLI::GemDecl], Array[String], Array[String], Array[String]) -> Array[RuspCLI::GemFound]
  def self.gems_resolve(root, decls, groups, errors, notes)
    found = [GemFound.new("")].first(0)
    pins = gems_lockfile(File.join(root, "Gemfile.lock"))
    pins = lock_gems(root) unless File.exist?(File.join(root, "Gemfile.lock")) # rusp.lock (cli/spinel_lock.rb)
    queue = [["", "", "", "", "", ""]].first(0) # name, reqs, path, wanted_by, autoreq, groups
    decls.each do |d|
      if d.name.empty?
        notes << "Gemfile:#{d.line}: #{d.note}"
        next
      end
      next unless groups.include?("*") || d.groups.any? { |g| groups.include?(g) }
      if !d.note.empty?
        errors << "UNSUPPORTED  #{d.name}: #{d.note}"
        next
      end
      queue << [d.name, d.reqs, d.path, "Gemfile", d.autoreq, d.groups.join(", ")]
    end
    i = 0
    while i < queue.length
      item = queue[i]
      i += 1
      name = item[0].to_s
      reqs = item[1].to_s
      path = item[2].to_s
      wanted_by = item[3].to_s
      autoreq = item[4].to_s
      grp = item[5].to_s
      pin = ""
      pins.each { |p| pin = p[1].to_s if p[0] == name }
      have = found.find { |f| f.name == name }
      if have
        unless have.bundled || have.version.empty? || gems_satisfies?(have.version, reqs)
          errors << "CONFLICT  #{name}: #{wanted_by} needs #{reqs}, but #{name} #{have.version} was chosen (for #{have.wanted_by})"
        end
        next
      end
      g = GemFound.new(name)
      g.wanted_by = wanted_by
      g.autoreq = autoreq
      g.groups = grp
      if name == "rusp" && path.empty?
        # `gem "rusp", "X"`: Rusp itself, the version this command is (rusp upgrade moves both)
        g.bundled = true
        g.origin = "Rusp"
        g.version = RUSP_VERSION
        unless gems_first_party?(RUSP_VERSION, reqs)
          errors << "MISSING  rusp (#{reqs}), named by the Gemfile: this is Rusp #{RUSP_VERSION}. Move the app with `rusp upgrade VERSION`"
          next
        end
        found << g
        next
      end
      if path.empty? && name.start_with?("rusp_")
        it = gems_integration_named(name.delete_prefix("rusp_"), root)
        unless it.nil?
          g.origin = "integration"
          g.integration = it.name
          g.dir = it.dir
          g.bundled = true # no -I root, no scan, no probe: its integration.rusp loads it
          g.version = gems_integration_version(it.dir)
          want = pin.empty? ? reqs : (reqs.empty? ? "= #{pin}" : "#{reqs}, = #{pin}")
          unless gems_first_party?(g.version, want)
            errors << "MISSING  #{name} (#{want}), needed by #{wanted_by}: the integration #{it.name} here (#{it.dir.delete_prefix(RUSP_HOME + "/")}) is #{g.version}"
            next
          end
          found << g
          next
        end
        if gems_candidates(name, root).empty?
          errors << "MISSING  #{name}, needed by #{wanted_by}: no first-party gem or integration named #{name.delete_prefix("rusp_")} (gems/#{name}/, lib/rusp/integrations/#{name.delete_prefix("rusp_")}/, vendor/gems/#{name}/ with an integration.rusp)"
          next
        end
      end
      if path.empty? && GEMS_RUSP_OWN.any? { |r| r[0] == name }
        g.bundled = true
        g.origin = "Rusp"
        found << g
        next
      end
      if path.empty? && !name.start_with?("rusp_")
        pv = integration_providing(name)
        unless pv.nil?
          # Rusp's package of the gem's API (integration.rusp `provides`): it
          # wins over a copy of the gem itself until the gem compiles with Rusp
          # as it is; nothing of the gem is resolved, scanned or compiled
          g.origin = "integration"
          g.integration = pv.name
          g.dir = pv.dir
          g.bundled = true
          g.version = gems_integration_version(pv.dir)
          found << g
          next
        end
      end
      if path.empty? && gems_rusp_provided?(name) && gems_candidates(name, root).none? { |c| c[2] == "vendor/gems" }
        # Rusp's implementation of the gem's API (GEMS_RUSP_PROVIDED): its
        # dependencies are not followed
        g.bundled = true
        g.origin = "provided"
        g.version = case name
                    when "zeitwerk" then GEMS_RUSP_ZEITWERK_VERSION
                    when "rack" then GEMS_RUSP_RACK_VERSION
                    when "bcrypt" then GEMS_RUSP_BCRYPT_VERSION
                    else GEMS_RUSP_API_VERSION
                    end
        unless reqs.empty? || gems_satisfies?(g.version, reqs)
          errors << "CONFLICT  #{name}: #{wanted_by} needs #{reqs}; Rusp provides its #{g.version} API"
          next
        end
        found << g
        next
      end
      if path.empty? && gems_spinel_provided?(name) && gems_candidates(name, root).none? { |c| c[2] == "vendor/gems" }
        g.bundled = true
        g.origin = "Spinel"
        found << g
        next
      end
      if !path.empty?
        unless File.directory?(path)
          errors << "MISSING  #{name}: path #{path} does not exist"
          next
        end
        g.dir = path
        g.origin = "path"
        g.version = gems_dir_version(path)
        g.spec = Dir.glob(File.join(path, "*.gemspec")).first.to_s
        # (an installed gem's directory: its gemspec is the installation's specifications/NAME-VERSION.gemspec)
        if g.spec.empty?
          sp = File.join(File.dirname(File.dirname(File.expand_path(path))), "specifications", File.basename(File.expand_path(path)) + ".gemspec")
          g.spec = sp if File.file?(sp)
        end
      else
        want = pin.empty? ? reqs : (reqs.empty? ? "= #{pin}" : "#{reqs}, = #{pin}")
        cands = gems_candidates(name, root)
        best = ["", "", "", ""]
        cands.each do |c|
          next unless gems_satisfies?(c[0].to_s, want)
          better = best[1].empty? ||
                   gems_origin_rank(c[2].to_s) < gems_origin_rank(best[2].to_s) ||
                   (c[2] == best[2] && gems_vcmp(c[0].to_s, best[0].to_s) > 0)
          best = c if better
        end
        if best[1].empty? && GEMS_KNOWN_CEXT.include?(name)
          g.cext = "a C extension written against CRuby's C API (no copy installed here)"
          g.origin = "RubyGems"
          found << g
          next
        end
        if best[1].empty?
          vs = cands.map { |c| c[0].to_s }.uniq
          req_txt = want.empty? ? "" : " (#{want})"
          cmd = want.empty? ? "gem install #{name}" : "gem install #{name} -v '#{want}'"
          has = vs.empty? ? "not installed" : "installed: #{vs.join(", ")}, none matches"
          errors << "MISSING  #{name}#{req_txt}, needed by #{wanted_by}: #{has}. Install it with `#{cmd}`, or vendor it under vendor/gems/#{name}-VERSION/"
          next
        end
        g.version = best[0].to_s
        g.dir = best[1].to_s
        g.origin = best[2].to_s
        g.spec = best[3].to_s
      end
      gems_read_spec(g)
      found << g
      g.deps.each { |dep| queue << [dep[0].to_s, dep[1].to_s, "", name, "-", grp] }
    end
    found
  end

  # ---- the compatibility check ---------------------------------------------------

  # The file a feature name resolves to under the roots ("" if none).
  #: (String, Array[String]) -> String
  def self.gems_feature_file(feature, roots)
    f = feature.end_with?(".rb") ? feature : feature + ".rb"
    roots.each do |r|
      p = File.join(r, f)
      return p if File.file?(p)
    end
    ""
  end

  # The files the entries reach through literal require / require_relative
  # / autoload, inside the roots (other requires are Spinel's libraries).
  #: (Array[String], Array[String]) -> Array[String]
  def self.gems_reachable(entries, roots)
    files = [""].first(0)
    entries.each { |e| files << e unless e.empty? || files.include?(e) }
    i = 0
    while i < files.length
      f = files[i]
      i += 1
      next unless File.file?(f)
      list = [""].first(0) # the words of a literal list's `each` just above
      var = ""
      left = 0
      File.read(f).each_line do |line|
        code = line.lstrip
        next if code.start_with?("#")
        if (lm = code.match(/%[wi][(\[{<]([^)\]}>]*)[)\]}>]\.each\s*(do|\{)\s*\|\s*(\w+)/))
          list = lm[1].to_s.split(" ").reject { |x| x.empty? }
          var = lm[3].to_s
          left = 3
        elsif left > 0
          left -= 1
          if (rm = code.match(/(require|require_relative)\s*\(?\s*"([^"]*)"/)) && rm[2].to_s.include?("\#{" + var + "}")
            list.each do |w|
              feat = rm[2].to_s.gsub("\#{" + var + "}", w)
              target = if rm[1].to_s == "require_relative"
                         p = File.expand_path(feat, File.dirname(f))
                         p.end_with?(".rb") ? p : p + ".rb"
                       else
                         gems_feature_file(feat, roots)
                       end
              files << target if !target.empty? && File.file?(target) && !files.include?(target)
            end
          end
        end
        code.scan(/(?:\A|[\s;(])(require|require_relative|autoload)\s*\(?\s*(?::\w+\s*,\s*)?["']([^"'#]+)["']/).each do |m|
          kind = m[0].to_s
          feat = m[1].to_s
          target = if kind == "require_relative"
                     p = File.expand_path(feat, File.dirname(f))
                     p.end_with?(".rb") ? p : p + ".rb"
                   else
                     gems_feature_file(feat, roots)
                   end
          files << target if !target.empty? && File.file?(target) && !files.include?(target)
        end
      end
    end
    files
  end

  # The constructs of one line of a gem's Ruby: [severity, message],
  # severity "refused" (Spinel stops the build) or "check" (compiles; may
  # fail at run time or be refused depending on how it is used).
  # Code with the contents of its string literals removed ("eval" in a
  # message is not a call).
  #: (String) -> String
  def self.gems_strip_strings(code)
    out = +""
    quote = ""
    i = 0
    while i < code.length
      ch = code[i].to_s
      if !quote.empty?
        if ch == "\\"
          i += 2
          next
        end
        if ch == quote
          quote = ""
          out << ch
        end
      elsif ch == "\"" || ch == "'"
        quote = ch
        out << ch
      else
        out << ch
      end
      i += 1
    end
    out
  end

  # Is a require's argument a path Spinel resolves when it compiles? A
  # literal; an interpolation of only the loop variable of a literal list
  # (`%w[a b].each { |f| require "x/#{f}" }`); File.expand_path("lit",
  # __FILE__ / __dir__) and File.join(__dir__, "lit").
  #: (String, String) -> bool
  def self.gems_static_path?(arg, loop_var)
    lit = arg.match(/\A(["'])([^"']*)\1/)
    if lit
      body = lit[2].to_s
      return true if lit[1] == "'" || !body.include?("\#{")
      return false if loop_var.empty?
      return body.gsub("\#{" + loop_var + "}", "").gsub("\#{" + loop_var + ".to_s}", "").include?("\#{") == false
    end
    return true if arg.match?(/\AFile\.expand_path\(\s*["'][^"'#]*["']\s*,\s*(__FILE__|__dir__)\s*\)/)
    return true if arg.match?(/\AFile\.join\(\s*__dir__\s*(,\s*["'][^"'#]*["']\s*)+\)/)
    false
  end

  # Of include, prepend and extend: the ones a gem defines as methods of
  # its own (`def prepend(path)`), whose calls are not Module's.
  $rusp_cli_own_words = [["", ""]].first(0) # [gem dir, words joined by ","]
  #: (RuspCLI::GemFound) -> Array[String]
  def self.gems_own_module_words(g)
    hit = $rusp_cli_own_words.find { |x| x[0] == g.dir }
    return hit[1].to_s.split(",") unless hit.nil?
    words = [""].first(0)
    Dir.glob(File.join(g.dir, "**/*.rb")).each do |f|
      src = File.read(f)
      %w[include prepend extend].each { |w| words << w if !words.include?(w) && src.match?(/^\s*def\s+#{w}\b/) }
    end
    $rusp_cli_own_words << [g.dir, words.join(",")]
    words
  end

  #: (String, String) -> Array[Array[String]]
  def self.gems_line_findings(raw, loop_var)
    out = [["", ""]].first(0)
    code = gems_strip_strings(raw)
    if code.match?(/\bdef\s+method_missing\b/)
      out << ["check", "method_missing: dispatched where Spinel knows the receiver's class; a DSL whose calls it cannot follow raises NoMethodError/NameError"]
    end
    return out if code.match?(/\A\s*def\s+(self\.)?\w+[?!=]?\s*(\(|\z)/) && !code.include?(";")
    if code.match?(/(\A|[^\w.:@$])eval\s*(\(|\s+[^\s=])/) || code.match?(/Kernel\.eval\b/)
      out << ["refused", "eval of a String (an AOT binary has no parser at run time)"]
    end
    if raw.match?(/instance_eval\s*\(?\s*(["'`]|%[qQ]?[\[{(<|!]|<<[~-]?["']?[A-Z]|[a-z_@][\w.@]*\s*[,)])/)
      out << ["refused", "instance_eval of a String (only the block form compiles)"]
    end
    if (ce = raw.match(/(class_eval|module_eval)\s*\(?\s*(.*)\z/))
      arg = ce[2].to_s
      if arg.match?(/\A(["']|%[qQ]?[\[{(<|!]|<<[~-]?)/)
        if arg.include?("\#{") || arg.match?(/\A<<[~-]?["]?[A-Z]/)
          out << ["check", "#{ce[1]} of a String: compiled only for a literal (or heredoc) whose interpolations are the loop variable of an enclosing `each` over a literal list; refused otherwise"]
        end
      elsif arg.match?(/\A[a-z_@][\w.@]*\s*(\)|,|\z)/) && !arg.start_with?("do")
        out << ["refused", "#{ce[1]} of a String only the run time has"]
      end
    end
    if code.match?(/(\A|[^\w.:@$])binding\b/) && !code.match?(/binding\.local_variable_get\(\s*:/) && !code.match?(/binding\s*=[^=]/)
      out << ["refused", "binding as an object (ERB#result(binding), binding.eval: no runtime scope table)"]
    end
    if (os = code.match(/\bObjectSpace\.(\w+)/)) && os[1] != "define_finalizer" && os[1] != "undefine_finalizer"
      out << ["refused", "ObjectSpace.#{os[1]} (no allocation registry; define_finalizer and ObjectSpace::WeakMap work)"]
    end
    if code.match?(/\b(TracePoint|set_trace_func|callcc|Continuation)\b/)
      out << ["refused", "TracePoint / set_trace_func / callcc (need an interpreter)"]
    end
    if code.match?(/\A\s*using\s+[A-Z]/)
      out << ["refused", "refinements (`using`)"]
    end
    if code.match?(/Class\.new\(\s*[a-z_@]/)
      out << ["refused", "Class.new with a superclass only the run time knows"]
    end
    if code.match?(/(\A|[\s;(])(include|prepend|extend)\b\s*\(?\s*(Module\.new\b|[a-z_@])/) && !code.match?(/(include|prepend|extend)\s*\(?\s*self\b/)
      out << ["refused", "include/prepend/extend of a module named by an expression, not a constant"]
    end
    # (`K.singleton_class.prepend(M)` on a constant is placed when the program is compiled)
    if (code.gsub(/[A-Z][\w:]*\.singleton_class\.(include|prepend)\b/, "").match?(/(\A|[^\w:])[a-z_@]\w*\.(include|prepend)[\s(]+[A-Z]/)) ||
       code.match?(/(\A|[^\w:])[a-z_@]\w*\.send\(\s*:(include|prepend)\b/)
      out << ["refused", "include/prepend on a class held in a variable (the ancestor chain is fixed at compile time)"]
    end
    if code.match?(/(\A|[^\w:])[a-z_@]\w*\.extend[\s(]+[A-Z]/)
      out << ["check", "extend on an object: compiled when Spinel traces the object to one `.new` (or in an `included` hook); refused otherwise"]
    end
    if code.match?(/define_method\s*\(?\s*[^\s:"'(]/) || raw.match?(/define_method\s*\(?\s*"[^"]*#\{/)
      out << ["check", "define_method with a computed name: compiled for a loop over a literal list or constant table, or a class macro called with literals; refused otherwise"]
    end
    if code.match?(/(\A|[.\s(])(send|__send__|public_send)\s*\(?\s*[^\s:"'()]/)
      out << ["check", "send with a computed name: compiles; a name the program never spells raises NoMethodError"]
    end
    if (rq = raw.match(/(\A|[^\w.:@$])(require|require_relative|load)\b\s*\(?\s*(.*)\z/))
      kind = rq[2].to_s
      arg = rq[3].to_s.strip
      next_ch = arg[0].to_s
      if kind == "load" && !arg.match?(/\A(File\.|__dir__|["'][^"']*\.rb["'])/)
        arg = "" # some other `load` (a DSL's own method), not Kernel#load of a file
      end
      if !arg.empty? && next_ch != "=" && next_ch != "?" && next_ch != ")" && next_ch != "," && !gems_static_path?(arg, loop_var)
        out << ["refused", "#{kind} of a path computed at run time: Rusp refuses run-time loading (the binary holds only the files it was compiled with); require the file literally"]
      end
      if arg.match?(/\A["'](objspace|ripper|coverage|continuation|tracer)["']/)
        out << ["refused", "require of a CRuby C library Spinel does not provide"]
      end
    end
    if (al = raw.match(/(\A|[^\w.:@$])autoload\s*\(?\s*[^,]+,\s*(.*)\z/))
      # (`autoload :Name,` with the path on the next line: read there, a literal as a rule)
      unless al[2].to_s.strip.empty? || gems_static_path?(al[2].to_s.strip, loop_var)
        out << ["refused", "autoload of a path computed at run time: Rusp refuses run-time loading"]
      end
    end
    if code.match?(/File\.(read|binread|readlines|foreach|open)\b.*(__dir__|__FILE__)/) || code.match?(/(__dir__|__FILE__).*File\.(read|binread|readlines|foreach|open)\b/)
      out << ["check", "reads a file beside the gem at run time: works only where the gem is installed"]
    end
    out
  end

  # Scans the gems' reachable Ruby; findings go to the owning gem.
  #: (Array[RuspCLI::GemFound], Array[String]) -> void
  def self.gems_scan(found, app_files)
    roots = [""].first(0)
    owners = [GemFound.new("")].first(0)
    found.each do |g|
      next if g.bundled || g.dir.empty?
      g.require_paths.each do |p|
        roots << File.join(g.dir, p)
        owners << g
      end
    end
    return if roots.empty?
    entries = [""].first(0)
    found.each do |g|
      next if g.bundled || g.dir.empty?
      e = gems_entry_file(g)
      if e.empty?
        # no entry file: every file of the gem's require paths
        g.require_paths.each { |p| Dir.glob(File.join(g.dir, p, "**/*.rb")).sort.each { |f| entries << f } }
      else
        entries << e
      end
    end
    # the gem files the app's own sources require by name
    app_files.each do |af|
      next unless File.file?(af)
      File.read(af).scan(/(?:\A|[\s;(])require\s*\(?\s*["']([^"'#]+)["']/).each do |m|
        t = gems_feature_file(m[0].to_s, roots)
        entries << t unless t.empty?
      end
    end
    gems_reachable(entries, roots).each do |f|
      owner = GemFound.new("")
      best = 0
      roots.each_with_index do |r, k|
        if f.start_with?(r + "/") && r.length > best
          best = r.length
          owner = owners[k]
        end
      end
      next if owner.name.empty?
      owner.files += 1
      rel = f.delete_prefix(owner.dir + "/")
      heredoc = ""
      in_doc = false
      def_indent = -1 # inside a method body when >= 0 (the def's indentation)
      def_name = ""   # ...and that method's name
      loop_var = ""   # the variable of a literal list's `each` just above
      loop_line = 0
      owner.paths << f
      n = 0
      # a gem that defines its own include/prepend/extend method calls that one
      own = gems_own_module_words(owner)
      File.read(f).each_line do |line|
        n += 1
        if in_doc
          in_doc = false if line.start_with?("=end")
          next
        end
        if line.start_with?("=begin")
          in_doc = true
          next
        end
        if !heredoc.empty?
          heredoc = "" if line.strip == heredoc
          next
        end
        break if line.start_with?("__END__")
        code = gen_strip_comment(line.chomp)
        next if code.strip.empty?
        hm = code.match(/<<[~-]?(["']?)([A-Z_][A-Z0-9_]*)\1/)
        heredoc = hm[2].to_s if hm && !code.match?(/\w\s*<<\s*[A-Z]/)
        indent = code.length - code.lstrip.length
        if def_indent < 0 && code.match?(/\A\s*def\s/) && !code.match?(/\)\s*=[^=~]|\bend\s*\z|\A\s*def\s+[\w.?!]+\s+=\s/)
          def_indent = indent
          def_name = code[/\A\s*def\s+(self\.)?(\w+)/, 2].to_s
        elsif def_indent >= 0 && indent <= def_indent && code.strip.match?(/\Aend\b/)
          def_indent = -1
        elsif def_indent >= 0 && code.match?(/define_method\s*\(?\s*[:"']/)
          owner.checks << "#{rel}:#{n}  define_method in a method body: refused when its block reads the method's locals and a subclass (or another object) may run it"
        end
        if (lm = code.match(/(%[wi][(\[{<][^)\]}>]*[)\]}>]|\[[^\]]*\])\.each(_with_index)?\s*(do|\{)\s*\|\s*(\w+)/))
          loop_var = lm[4].to_s
          loop_line = n
        end
        loop_var = "" if n - loop_line > 3
        gems_line_findings(code, loop_var).each do |fd|
          next if fd[1].start_with?("include/prepend/extend of a module named") && own.any? { |w| code.match?(/(\A|[\s;(])#{w}\b/) }
          # a receiverless include/prepend/extend with an argument in a
          # method's body is a call of the object's own method (a prop's
          # `prepend(path)`), or a mixin Spinel decides on: no scan refusal
          next if def_indent >= 0 && fd[1].start_with?("include/prepend/extend of a module named by an expression")
          # `base.include M` in a module's included/extended/inherited hook: Spinel places it where the hook fires
          next if def_indent >= 0 && GEMS_MIXIN_HOOKS.include?(def_name) && fd[1].match?(/\A(include\/prepend on a class held in a variable|extend on an object)/)
          if def_indent >= 0 && fd[0] == "refused" && fd[1].match?(/\A(Class\.new with a superclass only the run time knows|include\/prepend on a class held in a variable)/)
            # (in a method body: Spinel refuses it only where a call may run
            # it -- a gem's helper the app never calls compiles)
            owner.checks << "#{rel}:#{n}  #{fd[1].sub(/ \(the ancestor chain.*\z/, "")} in a method body: Spinel refuses it where a call may run it"
            next
          end
          if def_indent >= 0 && fd[0] == "refused" && fd[1].match?(/\A(require|require_relative|load|autoload) of a path computed at run time/)
            owner.checks << "#{rel}:#{n}  #{fd[1].sub(/: Rusp refuses.*\z/, "")} in a method body: compiles; the call raises LoadError where it runs"
            next
          end
          entry = "#{rel}:#{n}  #{fd[1]}"
          if fd[0] == "refused"
            owner.refused << entry
          else
            owner.checks << entry
          end
        end
      end
    end
  end

  # The gem's main file: require: "x" if given, else lib/<name>.rb or
  # lib/<name with - as />.rb ("" when there is none).
  #: (RuspCLI::GemFound) -> String
  def self.gems_entry_file(g)
    roots = g.require_paths.map { |p| File.join(g.dir, p) }
    names = [""].first(0)
    names << g.autoreq unless g.autoreq.empty? || g.autoreq == "-"
    names << g.name
    names << g.name.gsub("-", "/")
    names << g.name.gsub("-", "_")
    names.each do |nm|
      f = gems_feature_file(nm, roots)
      return f unless f.empty?
    end
    ""
  end

  # The feature `require "x"` lines of the manifest load for the Gemfile's
  # own default-group gems (Bundler.require), "" when it has no entry file.
  #: (RuspCLI::GemFound) -> String
  def self.gems_autorequire(g)
    return "" if g.autoreq == "-" || g.wanted_by != "Gemfile" || g.origin == "integration" || g.origin == "provided"
    return g.autoreq unless g.autoreq.empty?
    return "" if g.bundled # Spinel's own library: the app requires it where it uses it
    e = gems_entry_file(g)
    return "" if e.empty?
    g.require_paths.each do |p|
      r = File.join(g.dir, p) + "/"
      return e.delete_prefix(r).delete_suffix(".rb") if e.start_with?(r)
    end
    ""
  end

  # ---- reports ---------------------------------------------------------------------

  # Refused: a C extension or a Spinel refusal always; the source scan's
  # refusals unless RUSP_GEMS_FORCE=1 (the scan is a heuristic, Spinel's
  # verdict is not).
  #: (RuspCLI::GemFound) -> bool
  def self.gems_blocked?(g)
    return true if !g.cext.empty? || !g.spinel.empty?
    !g.refused.empty? && ENV["RUSP_GEMS_FORCE"] != "1"
  end

  # Where a copy was found, for the report.
  #: (RuspCLI::GemFound) -> String
  def self.gems_where(g)
    return g.dir.delete_prefix(RUSP_HOME + "/") if g.origin == "integration" && g.dir.start_with?(RUSP_HOME + "/")
    g.origin == "RubyGems" ? g.dir : g.dir.delete_prefix(Dir.pwd + "/")
  end

  # Prints the report of a check; answers whether nothing is refused or missing.
  #: (Array[RuspCLI::GemFound], Array[String], Array[String], bool) -> bool
  def self.gems_report(found, errors, notes, verbose)
    ok = errors.empty?
    found.each do |g|
      own = g.bundled && GEMS_RUSP_STDLIB.include?(g.name) # (lib/rusp/stdlib: Rusp's, ahead of Spinel's)
      label = g.bundled ? "#{g.name} (#{own ? "Rusp" : "Spinel"})" : "#{g.name} #{g.version}".strip
      grp = g.groups == "default" ? "" : " [#{g.groups}]"
      via = g.wanted_by == "Gemfile" ? "" : " (for #{g.wanted_by})"
      alt = GEM_ALTERNATIVES[g.name].to_s
      if g.origin == "integration"
        say "  ok       #{g.name} #{g.version}#{grp}: the integration `#{g.integration}` (#{gems_where(g)}), loaded by its integration.rusp, as `rusp integrations` lists it"
        next
      end
      if g.origin == "Rusp"
        if g.name == "rusp"
          say "  ok       rusp #{g.version}: Rusp itself"
        else
          say "  ok       #{g.name}#{grp}: provided by Rusp: #{GEMS_RUSP_OWN.find { |r| r[0] == g.name }.to_a[1]}"
        end
        next
      end
      if g.origin == "provided"
        why = GEMS_RUSP_PROVIDED.find { |r| r[0] == g.name }.to_a[1].to_s
        say "  ok       #{g.name}#{grp}#{via}: provided by Rusp (its #{g.version} API): #{why}; the gem itself is not compiled"
        next
      end
      if g.bundled
        say "  ok       #{label}#{grp}#{via}: #{own ? "Rusp's" : "Spinel's"} own library; `require \"#{g.name.gsub("-", "/")}\"` resolves without the gem"
        say "           note: #{alt}" unless alt.empty?
        next
      end
      if !g.cext.empty?
        ok = false
        say "  REFUSED  #{label}#{grp}#{via}: a C extension -- #{g.cext}. Rusp compiles a C extension only through Spinel's C-extension layer (the part of CRuby's C API Spinel implements), and loads nothing at run time."
        say "           #{alt.empty? ? "No built-in Rusp alternative." : "Instead: " + alt}"
        next
      end
      blocked = gems_blocked?(g)
      bad_dep = found.find { |d| d.name != g.name && gems_blocked?(d) && gems_depends_on?(found, g, d) }
      ok = false if blocked || !bad_dep.nil?
      status = blocked || !bad_dep.nil? ? "REFUSED" : "ok     "
      verdict = case g.probe
                when "ok" then "; Spinel's probe compiles it"
                when "refused" then "; Spinel refuses it"
                else ""
                end
      counts = g.refused.empty? && g.checks.empty? && g.spinel.empty? ? "" : " -- #{g.spinel.length + g.refused.length} refused, #{g.checks.length} to check"
      cx = g.cext_dir.empty? ? "" : "; its C extension compiled by Spinel's C-extension layer"
      say "  #{status}  #{label}#{grp}#{via}: #{gems_where(g)} (#{g.files} file#{g.files == 1 ? "" : "s"} scanned#{cx}#{verdict})#{counts}"
      say "           its dependency #{bad_dep.name} is refused" unless bad_dep.nil?
      if blocked && !alt.empty?
        say "           instead: #{alt}"
      elsif !alt.empty?
        say "           note: Rusp already does this job -- #{alt}"
      end
      limit = verbose ? 100000 : 6
      g.spinel.each_with_index do |r, k|
        say "           spinel   #{r}" if k < limit
      end
      say "           ... #{g.spinel.length - limit} more (rusp gems:check --verbose)" if g.spinel.length > limit
      g.refused.each_with_index do |r, k|
        say "           refused  #{r}" if k < limit
      end
      say "           ... #{g.refused.length - limit} more refused (rusp gems:check --verbose)" if g.refused.length > limit
      g.checks.each_with_index do |c, k|
        say "           check    #{c}" if k < limit
      end
      say "           ... #{g.checks.length - limit} more to check (rusp gems:check --verbose)" if g.checks.length > limit
    end
    errors.each { |e| say "  #{e}" }
    notes.each { |n| say "  note     #{n}" }
    ok
  end

  # The app's own Ruby (its literal requires of gem files are scanned too):
  # a single-file app's APP.rb, or app/, config/ and lib/.
  #: (String) -> Array[String]
  def self.gems_app_sources(root)
    (Dir.glob(File.join(root, "*.rb")) + Dir.glob(File.join(root, "app/**/*.rb")) + Dir.glob(File.join(root, "config/**/*.rb")) +
     Dir.glob(File.join(root, "lib/**/*.rb"))).sort
  end

  # Does the app's own code use a concern (ActiveSupport::Concern), current
  # attributes (as an authentication generator writes them) or a settings
  # object (ActiveSupport::OrderedOptions.new, in its code or its tests)?
  #: (String) -> bool
  def self.gems_app_provided?(root)
    gems_app_sources(root).any? do |f|
      File.read(f).each_line.any? { |l| !l.lstrip.start_with?("#") && l.match?(/\bActiveSupport::(Concern|CurrentAttributes)\b/) }
    end || !gems_app_options_files(root).empty?
  end

  # The app's files (its code and tests) that make a settings object
  # (ActiveSupport::OrderedOptions.new / InheritableOptions.new).
  #: (String) -> Array[String]
  def self.gems_app_options_files(root)
    (gems_app_sources(root) + Dir.glob(File.join(root, "test/**/*.rb")).sort).select do |f|
      File.read(f).each_line.any? { |l| !l.lstrip.start_with?("#") && l.match?(/\bActiveSupport::(Ordered|Inheritable)Options\.new\b/) }
    end
  end

  # The accessors of the app's own settings objects, when no gem on the
  # provided API brings them (gems_options_code): the names the app sets
  # and reads on them (cli/lowering.rb, lower_option_names).
  #: (String) -> String
  def self.gems_app_options_code(root)
    files = gems_app_options_files(root)
    return "" if files.empty?
    lower_options_code(lower_option_names(files, false))
  end

  # The -I roots of the found third-party gems (a first-party gem is an
  # integration: its manifest loads it, with require_relative), and when a
  # gem depends on a library whose API Rusp provides, lib/rusp/provided and
  # the build's one-line files for that library's other features.
  #: (Array[RuspCLI::GemFound]) -> Array[String]
  def self.gems_roots(found)
    out = [""].first(0)
    found.each do |g|
      next if g.bundled || g.dir.empty?
      g.require_paths.each do |p|
        d = File.join(g.lowered_dir.empty? ? g.dir : g.lowered_dir, p)
        out << d if Dir.exist?(d) && !out.include?(d)
      end
    end
    found.each { |g| out << g.cext_dir unless g.cext_dir.empty? || out.include?(g.cext_dir) }
    if gems_provided_used?(found)
      out << File.join(RUSP_HOME, "lib/rusp/provided")
      stubs = gems_provided_stubs(found)
      out << stubs unless stubs.empty?
    end
    out
  end

  # The provided feature a gem's `require "active_support/core_ext/object/blank"`
  # stands for: the library's own file in lib/rusp/provided ("" for a
  # feature of no provided library).
  #: (String) -> String
  def self.gems_provided_top(feature)
    top = feature.split("/").first.to_s
    return "" unless GEMS_PROVIDED_FEATURES.include?(top)
    case top
    when "zeitwerk" then "zeitwerk"
    when "rack" then "rack"
    when "bcrypt" then "bcrypt"
    when "rails" then "rails"
    when "active_support" then "active_support"
    when "action_controller", "action_dispatch", "abstract_controller" then "action_controller"
    when "action_view" then "action_view"
    when "active_record", "active_model" then "active_record"
    else "rails"
    end
  end

  # tmp/rusp/provided: for each feature of a provided library that the gems'
  # files require and lib/rusp/provided does not hold, a file that requires
  # the library's own (`require "active_support"`). Answers the directory,
  # "" when no gem requires such a feature.
  #: (Array[RuspCLI::GemFound]) -> String
  def self.gems_provided_stubs(found)
    have = File.join(RUSP_HOME, "lib/rusp/provided")
    dir = File.join(Dir.pwd, "#{gen_dir}/provided")
    wrote = false
    found.each do |g|
      next if g.bundled || g.dir.empty?
      files = g.paths.empty? ? g.require_paths.flat_map { |p| Dir.glob(File.join(g.dir, p, "**/*.rb")) } : g.paths
      files.each do |f|
        next unless File.file?(f)
        File.read(f).scan(/(?:\A|[\s;(])require\s*\(?\s*["']([a-z0-9_\/]+)["']/).each do |m|
          feat = m[0].to_s
          top = gems_provided_top(feat)
          next if top.empty? || File.exist?(File.join(have, feat + ".rb"))
          path = File.join(dir, feat + ".rb")
          next if File.exist?(path)
          mkdir_p(File.dirname(path))
          File.write(path, "# Generated by rusp build: #{feat} is part of an API Rusp provides (lib/rusp/provided).\nrequire #{top.dump}\n")
          wrote = true
        end
      end
    end
    wrote || Dir.exist?(dir) ? dir : ""
  end

  # ---- Spinel's verdict: probes ----------------------------------------------------

  #: () -> String
  def self.gems_cache_dir
    d = ENV["RUSP_CACHE_DIR"].to_s
    if d.empty?
      x = ENV["XDG_CACHE_HOME"].to_s
      x = File.join(ENV["HOME"].to_s, ".cache") if x.empty?
      d = File.join(x, "rusp")
    end
    File.join(d, "gems")
  end

  #: (Array[String]) -> String
  def self.gems_fingerprint(files)
    s = +""
    files.each do |f|
      next unless File.file?(f)
      s << f << " " << File.size(f).to_s << " " << File.mtime(f).to_f.to_s << "\n"
    end
    s
  end

  # What a probe's verdict depends on besides the gem: the Spinel revision
  # and Rusp's lib/ (whole-program interactions), read once.
  #: () -> String
  def self.gems_toolchain_print
    if $rusp_cli_rusp_print.empty?
      $rusp_cli_spinel_rev = spinel_revision
      # (Spinel by its revision and its binary: another build of one revision probes again)
      $rusp_cli_rusp_print = $rusp_cli_spinel_rev + " " + toolchain_identity(spinel_bin) + " " + RUSP_VERSION + "\n" + gems_fingerprint(Dir.glob(File.join(RUSP_HOME, "lib/**/*.rb")).sort)
    end
    $rusp_cli_rusp_print
  end

  # The probe's cache key: the gem and its dependencies (their files), the toolchain.
  #: (RuspCLI::GemFound, Array[RuspCLI::GemFound]) -> String
  def self.gems_probe_key(g, found)
    s = +"probe 2\n#{g.name} #{g.version} #{g.dir}\n"
    found.each do |o|
      next unless o.name == g.name || gems_depends_on?(found, g, o)
      s << o.name << " " << o.version << " " << o.dir << "\n"
      s << gems_fingerprint(o.paths)
    end
    s << gems_toolchain_print
    g.name.gsub(/[^\w.-]/, "_") + "-" + g.version + "-" + Rusp::Digest::SHA256.hexdigest(s)[0, 16]
  end

  # Spinel's refusal lines in a compile's output: [file, line, message]
  # ("" file for an internal error that names none).
  #: (String) -> Array[Array[String]]
  def self.gems_spinel_refusals(out)
    res = [["", "", ""]].first(0)
    out.each_line do |raw|
      l = raw.chomp
      next unless l.start_with?("spinel: ")
      next if l.include?(": warning: ") || l.match?(/\Aspinel: \d+ refusals?, nothing written/)
      m = l.match(/\Aspinel: (\/[^:]+):(\d+)(?::\d+)?: (.*)\z/)
      if m
        res << [m[1].to_s, m[2].to_s, m[3].to_s]
      elsif l.match?(/\Aspinel: (internal error|error)/)
        res << ["", "", l.delete_prefix("spinel: ")]
      end
    end
    res
  end

  # Puts each refusal on the gem whose files hold it; one outside every
  # gem (Rusp's lib, Spinel's packages) goes to `blame` (the gem whose
  # probe or build it appeared in), saying where it is. Answers how many
  # refusals no gem took (blame nil).
  #: (Array[Array[String]], Array[RuspCLI::GemFound], RuspCLI::GemFound?) -> Integer
  def self.gems_attribute(refusals, found, blame)
    loose = 0
    pkgs = File.join(File.dirname(spinel_bin), "packages") + "/"
    lib = File.join(RUSP_HOME, "lib") + "/"
    refusals.each do |r|
      file = r[0].to_s
      owner = nil
      best = 0
      found.each do |g|
        next if g.dir.empty? || g.bundled
        if file.start_with?(g.dir + "/") && g.dir.length > best
          best = g.dir.length
          owner = g
        end
        # (a file of the build's lowered copy is the gem's own, line for line)
        if !g.lowered_dir.empty? && file.start_with?(g.lowered_dir + "/")
          best = g.lowered_dir.length
          owner = g
          file = File.join(g.dir, file.delete_prefix(g.lowered_dir + "/"))
        end
      end
      if owner
        owner.spinel << "#{file.delete_prefix(owner.dir + "/")}:#{r[1]}  #{r[2]}"
        owner.probe = "refused"
        next
      end
      where = if file.empty?
                "the compiler"
              elsif file.start_with?(lib)
                "Rusp's lib/#{file.delete_prefix(lib)}:#{r[1]}"
              elsif file.start_with?(pkgs)
                "Spinel's packages/#{file.delete_prefix(pkgs)}:#{r[1]}"
              else
                "#{file}:#{r[1]}"
              end
      if blame
        blame.spinel << "in #{where}, once this gem is compiled in: #{r[2]}"
        blame.probe = "refused"
      else
        loose += 1
        say "           spinel   #{where}: #{r[2]}"
      end
    end
    loose
  end

  # Reads a cached probe verdict into the gem; answers whether there was one.
  #: (RuspCLI::GemFound, Array[RuspCLI::GemFound], String) -> bool
  def self.gems_probe_cached(g, found, key)
    path = File.join(gems_cache_dir, key + ".txt")
    return false unless File.exist?(path)
    lines = File.read(path).split("\n")
    return false if lines.empty?
    if lines[0] == "ok"
      g.probe = "ok"
      return true
    end
    refusals = [["", "", ""]].first(0)
    lines[1..].to_a.each do |l|
      parts = l.split("\t")
      refusals << [parts[0].to_s, parts[1].to_s, parts[2..].to_a.join("\t")]
    end
    g.probe = "refused"
    gems_attribute(refusals, found, g)
    true
  end

  # Spinel's verdict on one gem: a one-route app that requires it (the
  # whole of Rusp's lib with it, as in a real app, since a gem can make
  # Spinel refuse a line elsewhere), compiled to C by `rusp build` in a
  # child process (`-c`: Spinel's analysis, where every refusal is; the C
  # compiler's step is the real build's). Cached by gems_probe_key.
  #: (RuspCLI::GemFound, Array[RuspCLI::GemFound]) -> void
  def self.gems_probe(g, found)
    key = gems_probe_key(g, found)
    return if gems_probe_cached(g, found, key)
    feature = gems_autorequire_feature(g)
    if feature.empty?
      g.checks << "no entry file (lib/#{g.name}.rb) to probe: Spinel compiles what the app requires of it"
      return
    end
    dir = File.join(gems_cache_dir, "probe-" + key)
    mkdir_p(dir)
    app = File.join(dir, "app.rb")
    File.write(app, "# Generated by `rusp gems:check`: does Spinel compile #{g.name} #{g.version} with Rusp?\n" \
                    "require_relative #{File.join(RUSP_HOME, "lib/rusp").dump}\n#{gems_rails_provided?(found) ? "require \"rails\"\n" + gems_options_code(found, [""].first(0)) : ""}require #{feature.dump}\n#{gems_rails_provided?(found) ? lower_boot_lines : ""}\n" \
                    "class RuspGemProbeController < Rusp::Controller\n  def index\n    render plain: \"ok\"\n  end\nend\n\n" \
                    "Rusp.routes do\n  root \"rusp_gem_probe#index\"\nend\n\nRusp.run\n")
    out_c = File.join(dir, "probe.c")
    File.delete(out_c) if File.exist?(out_c)
    status("probing", "#{g.name} #{g.version} with Spinel (cached after the first time)")
    ENV["RUSP_GEMS_PROBE"] = "1"
    ENV["RUSP_GEMS_PROBE_DIRS"] = gems_roots(found).join("\n")
    ENV["RUSP_WEBSOCKETS"] = "1"
    ENV["RUSP_SKIP_SPINEL_CHECK"] = "1"
    # (--verbose: Spinel's own output, where its refusal lines are, comes
    # back with the stages)
    limit = gems_probe_timeout
    res = with_spinner("Probing the gems with Spinel (a scratch app that requires each one)") { capture_limited(self_command + ["build", app, "-o", out_c, "--verbose"], limit) }
    out = res[0].to_s
    ENV.delete("RUSP_GEMS_PROBE")
    ENV.delete("RUSP_GEMS_PROBE_DIRS")
    File.write(File.join(dir, "probe.log"), out)
    if res[1] == "timeout"
      # (not cached: a later run, or a longer RUSP_GEMS_PROBE_TIMEOUT, probes it again)
      g.probe = "refused"
      gems_attribute([["", "", "Spinel did not finish compiling it within #{duration_text(limit.to_f)} (RUSP_GEMS_PROBE_TIMEOUT, in seconds; 0 for no limit)"]], found, g)
      return
    end
    ok = File.exist?(out_c)
    refusals = gems_spinel_refusals(out)
    if !ok && refusals.empty?
      tail = out.split("\n").last(3).join(" / ")
      refusals << ["", "", "the probe failed without a refusal line: #{tail}"]
    end
    cache = +(ok ? "ok\n" : "refused\n")
    refusals.each { |r| cache << r[0].to_s << "\t" << r[1].to_s << "\t" << r[2].to_s << "\n" }
    File.write(File.join(gems_cache_dir, key + ".txt"), cache)
    File.delete(out_c) if ok
    if ok
      g.probe = "ok"
    else
      g.probe = "refused"
      gems_attribute(refusals, found, g)
    end
  end

  # How long one gem's probe may run (RUSP_GEMS_PROBE_TIMEOUT seconds,
  # default 1800; 0: no limit): a gem of hundreds of files can keep Spinel's
  # analysis going for hours, and `rusp convert` or `rusp build` with it.
  #: () -> Integer
  def self.gems_probe_timeout
    v = ENV["RUSP_GEMS_PROBE_TIMEOUT"].to_s
    v.match?(/\A\d+\z/) ? v.to_i : 1800
  end

  # capture with a time limit (seconds; 0: none): [output, "timeout" or ""].
  # The command's whole process group is stopped when the time is up.
  #: (Array[String], Integer) -> Array[String]
  def self.capture_limited(argv, secs)
    return [capture(argv), ""] if secs <= 0 || windows_host?
    r, w = IO.pipe
    pid = Process.spawn(*argv, out: w, err: w, pgroup: true)
    w.close
    buf = +""
    reader = Thread.new { buf << r.read.to_s }
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + secs
    timed_out = false
    while Process.wait(pid, Process::WNOHANG).nil?
      if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        timed_out = true
        begin
          Process.kill("-TERM", pid)
          sleep 2
          Process.kill("-KILL", pid)
        rescue SystemCallError
          nil
        end
        begin
          Process.wait(pid)
        rescue SystemCallError
          nil
        end
        break
      end
      sleep 0.5
    end
    reader.join(5)
    r.close unless r.closed?
    [buf, timed_out ? "timeout" : ""]
  rescue SystemCallError
    ["", ""]
  end

  # The feature that loads a gem (`require "x"`), "" when it has no entry file.
  #: (RuspCLI::GemFound) -> String
  def self.gems_autorequire_feature(g)
    return g.autoreq unless g.autoreq.empty? || g.autoreq == "-"
    e = gems_entry_file(g)
    return "" if e.empty?
    g.require_paths.each do |p|
      r = File.join(g.dir, p) + "/"
      return e.delete_prefix(r).delete_suffix(".rb") if e.start_with?(r)
    end
    ""
  end

  # spinel_compile's run of Spinel: as system(), but when the build has
  # gems its output is read too, and a refusal in a gem's file is reported
  # against that gem (with Rusp's alternative when there is one).
  #: (Array[String]) -> bool
  def self.gems_spinel_system(argv)
    o = argv.index("-o")
    out_path = o ? argv[o + 1].to_s : ""
    buf = compile_in_stages(argv) # each phase a stage; the raw output in log/build.log (cli/ui.rb)
    if !out_path.empty? && File.exist?(out_path)
      app_warnings(buf)
      return true
    end
    stage_done(false, "")
    refusals = gems_spinel_refusals(buf)
    print_refusals(buf) # file:line, the source line, why, and the fix (cli/check.rb)
    compile_failure_tail(buf) if refusal_rows(buf).empty?
    unless refusals.empty? || $rusp_cli_gem_found.empty?
      found = $rusp_cli_gem_found
      found.each { |g| g.spinel.clear }
      say ""
      status("gems", "Spinel refused the build:")
      loose = gems_attribute(refusals, found, nil)
      found.each do |g|
        next if g.spinel.empty?
        alt = GEM_ALTERNATIVES[g.name].to_s
        say "  REFUSED  #{g.name} #{g.version}: #{gems_where(g)}"
        g.spinel.each { |r| say "           spinel   #{r}" }
        say "           instead: #{alt}" unless alt.empty?
      end
      if loose > 0
        say "           (#{loose} refusal#{loose == 1 ? "" : "s"} outside the gems' files: a gem can cause one in Rusp's lib or a Spinel package; `rusp gems:check` probes each gem alone)"
      end
    end
    false
  end

  # `rusp gems:check [--verbose] [--fast]`: every group of the Gemfile;
  # each Gemfile gem is probed with Spinel (cached) unless --fast. Exits 1
  # when a gem is refused or missing.
  #: (Array[String]) -> void
  def self.gems_check_command(args)
    root = Dir.pwd
    gemfile = File.join(root, "Gemfile")
    gems_adapter_fix(root).each { |c| status("fixed", "#{c}") } if args.include?("--fix")
    adapter_problems = gems_adapter_check(root)
    unless File.exist?(gemfile)
      die("no Gemfile here (see docs/tooling.md#gems)") if adapter_problems.empty?
      adapter_problems.each { |pr| say((pr.include?(" does that job ") ? "  DEVGEM   " : "  ADAPTER  ") + pr) }
      exit(1)
    end
    decls = gems_parse_gemfile(File.read(gemfile), root)
    errors = [""].first(0)
    notes = [""].first(0)
    found = gems_resolve(root, decls, ["*"], errors, notes)
    found.each { |g| gems_cext_build(g) }
    $rusp_cli_forced_int = [""].first(0)
    $rusp_cli_forced_set = true
    found.each { |g| $rusp_cli_forced_int << g.integration unless g.integration.empty? }
    gems_scan(found, gems_app_sources(root))
    lower_gems(found)
    fast = args.include?("--fast")
    unless fast
      found.each do |g|
        next if g.bundled || g.dir.empty? || !g.cext.empty? || g.wanted_by != "Gemfile"
        if found.any? { |d| !d.cext.empty? && gems_depends_on?(found, g, d) }
          next # a dependency is a C extension: refused already
        end
        gems_probe(g, found)
      end
    end
    n = decls.count { |d| !d.name.empty? }
    dev = decls.count { |d| !d.name.empty? && !d.groups.include?("default") }
    deps = found.count { |g| g.wanted_by != "Gemfile" }
    say "Gemfile: #{n} gem#{n == 1 ? "" : "s"}, #{deps} dependenc#{deps == 1 ? "y" : "ies"}#{dev > 0 ? "; #{dev} only in other groups (development, test): not compiled into the release binary" : ""}"
    gems_ok = gems_report(found, errors, notes, args.include?("--verbose") || args.include?("-v"))
    adapter_problems.each { |pr| say((pr.include?(" does that job ") ? "  DEVGEM   " : (pr.match?(/ (mounts|uses Rusp::)/) ? "  TOOL     " : "  ADAPTER  ")) + pr) }
    ok = gems_ok && adapter_problems.empty?
    used = File.exist?("config/routes.rb") ? integrations_used.map { |i| i.name + (gems_forced_integration?(i.name) ? " (Gemfile)" : "") } : $rusp_cli_forced_int.map { |n| n + " (Gemfile)" }
    say "Integrations compiled in: #{used.join(", ")} (`rusp integrations` lists them all)" unless used.empty?
    if ok
      say fast ? "No refusals found by the source scan (--fast: Spinel was not asked; a gem passes only when Spinel compiles it)." : "All gems compile with Spinel."
    else
      say "Rusp supports a gem only if Spinel can compile it into the binary: the gems above are refused." unless gems_ok
      say "rusp gems:check --fix adds the adapter and tool gem lines and puts Rusp's gems in place of the driver and development gems they replace." unless adapter_problems.empty?
      exit(1)
    end
  end

  # Does gem g (transitively) depend on gem d?
  #: (Array[RuspCLI::GemFound], RuspCLI::GemFound, RuspCLI::GemFound) -> bool
  def self.gems_depends_on?(found, g, d)
    seen = [g.name]
    i = 0
    while i < seen.length
      cur = found.find { |x| x.name == seen[i] }
      i += 1
      next if cur.nil?
      cur.deps.each do |dep|
        n = dep[0].to_s
        return true if n == d.name
        seen << n unless seen.include?(n)
      end
    end
    false
  end

  # Called by build / build_single: resolves the Gemfile in root for the
  # build's groups, runs the source scan and reads cached probe verdicts
  # (the build's own compile is Spinel's verdict on the rest), stops on a
  # refusal, sets the -I roots, and answers the manifest lines: the
  # Gemfile gems' requires ($LOAD_PATH lines for the interpreter) and, when
  # telemetry wants it, tmp/rusp/gem_telemetry.rb.
  # mode: "app", "test", "runner". A release build takes the default and
  # :production groups, a development build :development, `rusp test` :test too.
  #: (String, String, bool, bool) -> String
  def self.gems_prepare(root, mode, dev, compile)
    $rusp_cli_gem_dirs = [""].first(0)
    $rusp_cli_gem_found = [GemFound.new("")].first(0)
    $rusp_cli_provided_boot = false
    probe_dirs = ENV["RUSP_GEMS_PROBE_DIRS"].to_s
    if ENV["RUSP_GEMS_PROBE"] == "1"
      probe_dirs.split("\n").each { |d| $rusp_cli_gem_dirs << d unless d.empty? }
      return ""
    end
    $rusp_cli_forced_int = [""].first(0)
    $rusp_cli_forced_set = true
    $rusp_cli_gem_tm = gems_telemetry_wanted?(mode, dev)
    gemfile = File.join(root, "Gemfile")
    return "" unless File.exist?(gemfile)
    groups = ["default"]
    groups << "production" if mode == "app" && !dev
    groups << "development" if dev || mode != "app"
    groups << "test" if mode == "test"
    decls = gems_parse_gemfile(File.read(gemfile), root)
    errors = [""].first(0)
    notes = [""].first(0)
    # Only `rusp build` (and check, gems:check) resolves the Gemfile and
    # says so; the commands on Fluxpinel (server, console, test, runner,
    # routes, generate, db:...) take the last resolution of these groups,
    # unless the Gemfile, rusp.lock or a gem's gemspec changed since
    # (gems_resolution_load), and say nothing of the gems.
    quiet = !compile && !$rusp_cli_check
    rkey = gems_resolution_key(root, groups)
    cached = quiet ? gems_resolution_load(root, groups, rkey) : nil
    found = cached.nil? ? gems_resolve(root, decls, groups, errors, notes) : cached
    found.each { |g| $rusp_cli_forced_int << g.integration unless g.integration.empty? }
    found.each { |g| gems_cext_build(g) } if cached.nil?
    $rusp_cli_cext_links = [""].first(0)
    found.each { |g| g.cext_links.each { |a| $rusp_cli_cext_links << a } }
    if cached.nil?
      gems_scan(found, gems_app_sources(root))
      gem_files = [""].first(0)
      found.each do |g|
        next if g.bundled || g.dir.empty?
        g.require_paths.each { |p| Dir.glob(File.join(g.dir, p, "**/*.rb")).each { |f| gem_files << f } }
      end
      lower_class_settings_read(gem_files, Dir.glob(File.join(root, "config/initializers/*.rb")).sort)
      lower_gems(found) # hook mixins and Zeitwerk loaders resolved at build time (cli/lowering.rb)
    end
    gems_engine_roots(found) # (every command: an engine's app/ folders are app code)
    $rusp_cli_ctrl_roots = lower_controller_roots(gems_app_sources(root))
    found.each do |g|
      next if !cached.nil? || g.bundled || g.dir.empty? || !g.cext.empty? || g.wanted_by != "Gemfile"
      gems_probe_cached(g, found, gems_probe_key(g, found))
    end
    if $rusp_cli_check && (!errors.empty? || found.any? { |g| gems_blocked?(g) })
      # `rusp check` reported these gems already: the app's own code is
      # checked without them (and without what depends on them)
      found = found.reject { |g| gems_blocked?(g) || found.any? { |d| d.name != g.name && gems_blocked?(d) && gems_depends_on?(found, g, d) } }
      errors.clear
    end
    if !errors.empty? || found.any? { |g| gems_blocked?(g) }
      status("gems", "the Gemfile's gems (#{groups.join(", ")}) cannot all be compiled:")
      gems_report(found, errors, notes, false)
      die("gems refused (above): Rusp supports a gem only if Spinel can compile it into the binary (`rusp gems:check --verbose` for every finding)")
    end
    gems_resolution_save(root, groups, rkey, found) if cached.nil? && !$rusp_cli_check
    # The development tools (rusp lint, rusp lsp, rusp console) run beside
    # the app, never in it: their gems are not on its load path.
    found = found.reject { |g| GEMS_DEV_TOOLS.include?(g.name) }
    if File.exist?(File.join(root, "config/routes.rb")) && !$rusp_cli_check && cached.nil?
      # no Gemfile.lock: rusp.lock pins the versions resolved (cli/spinel_lock.rb; `rusp check` writes nothing)
      wanted = decls.map { |d| d.name } + found.map { |g| g.name }
      lock_record_gems(root, wanted, found.reject { |g| g.bundled || g.dir.empty? }.map { |g| [g.name, g.version] })
    end
    if ENV["RUSP_GEMS_FORCE"] == "1" && found.any? { |g| !g.refused.empty? }
      status("gems", "RUSP_GEMS_FORCE=1: past the source scan's refusals; Spinel's verdict still stands")
    end
    lines = +"# gems (Gemfile, groups: #{groups.join(", ")})\n"
    names = [""].first(0)
    found.each do |g|
      next if g.dir.empty? && !g.bundled
      names << (g.bundled && g.integration.empty? ? g.name : "#{g.name} #{g.version}".strip)
      next if g.bundled
      $rusp_cli_gem_found << g
      unless g.checks.empty? || quiet
        status("warning", "#{g.name}: #{g.checks.length} construct#{g.checks.length == 1 ? "" : "s"} Spinel may not follow (rusp gems:check)")
      end
    end
    gems_roots(found).each do |d|
      $rusp_cli_gem_dirs << d
      lines << "$LOAD_PATH.unshift(#{d.dump})\n" unless compile
    end
    # (gems on the provided API find the framework loaded, as in the apps
    # they were written for: a guarded `require "x/railtie"`)
    lines << "require \"rails\"\n" << gems_options_code(found, (gems_app_sources(root) + gems_app_options_files(root)).uniq) if gems_rails_provided?(found)
    # (the framework the provided API stands for loads erb: a gem written for
    # it uses ERB::Util without requiring it)
    lines << "require \"erb\"\n" if gems_rails_provided?(found) && gem_files.any? { |f| File.read(f).match?(/\bERB(?:::|\.)/) }
    lines << "require_relative #{File.join(RUSP_HOME, "lib/rusp/provided/erb_util").dump}\n" if gems_rails_provided?(found) && gem_files.any? { |f| File.read(f).include?("ERB::Util.json_escape") }
    # (a single-file app has no database: a gem's while_preventing_writes just runs its block)
    if gems_rails_provided?(found) && !File.exist?(File.join(root, "config/routes.rb")) && gem_files.any? { |f| File.read(f).include?("while_preventing_writes") }
      lines << "require_relative #{File.join(RUSP_HOME, "lib/rusp/provided/no_db_writes").dump}\n"
    end
    found.each do |g|
      r = gems_autorequire(g)
      lines << "require #{r.dump}\n" unless r.empty?
    end
    # gems on Rusp's provided API: their initializers and load hooks run
    # once the app is loaded (after config/initializers; a single-file app
    # right after its gems)
    $rusp_cli_provided_boot = gems_rails_provided?(found)
    # The app's own concerns (`extend ActiveSupport::Concern`, `included do`)
    # and Current (`< ActiveSupport::CurrentAttributes`), with no gem on the
    # provided API: lib/rusp/provided/active_support.rb alone (Current's reset as each request
    # begins: lower_current_reset_lines)
    if !$rusp_cli_provided_boot && gems_app_provided?(root)
      lines << "require_relative #{File.join(RUSP_HOME, "lib/rusp/provided/active_support").dump}\n"
      lines << gems_app_options_code(root)
    end
    lines << lower_boot_lines if $rusp_cli_provided_boot && !File.exist?(File.join(root, "config/routes.rb"))
    unless File.exist?(File.join(root, "config/routes.rb"))
      # a single-file app (no integrations_requires): the Gemfile's
      # integrations here, then the telemetry wrappers
      src = gems_app_sources(root).map { |f| File.read(f).lines.reject { |l| l.lstrip.start_with?("#") }.join }.join("\n")
      ints = gems_single_integrations(root, src)
      unless ints.empty?
        lines << "require_relative #{File.join(RUSP_HOME, "lib/rusp").dump}\n"
        ints.each { |it| lines << gems_integration_lines(it, src) }
      end
      lines << gems_telemetry(root, $rusp_cli_gem_found, ints, src) if $rusp_cli_gem_tm
    end
    status("gems", "#{names.join(", ")}") unless names.empty? || quiet
    lines
  end

  # The first-party development tools: never loaded into the app.
  GEMS_DEV_TOOLS = %w[rusp_linter rusp_lsp rusp_console]

  # The last resolution of the Gemfile's groups (tmp/rusp/gems_resolution_<groups>.json):
  # its key is this Rusp, the groups, the Gemfile and rusp.lock.
  #: (String, Array[String]) -> String
  def self.gems_resolution_key(root, groups)
    text = [RUSP_VERSION, groups.join(","), ENV["RUSP_GEMS_FORCE"].to_s] +
           %w[Gemfile rusp.lock].map { |f| p = File.join(root, f); File.exist?(p) ? File.read(p) : "" }
    Rusp::Digest::SHA256.hexdigest(text.join("\n\u0001"))
  end

  #: (String, Array[String]) -> String
  def self.gems_resolution_file(root, groups)
    File.join(root, "#{gen_dir}/gems_resolution_#{groups.join("_")}.json") # (one per set of groups: a build and the console alternate)
  end

  # The gems of the last resolution under key; nil when there is none, the
  # key differs, or a gem's directory, gemspec or lowered copy changed or
  # went away since.
  #: (String, Array[String], String) -> Array[RuspCLI::GemFound]?
  def self.gems_resolution_load(root, groups, key)
    path = gems_resolution_file(root, groups)
    return nil unless File.file?(path)
    require "json"
    data = JSON.parse(File.read(path))
    return nil unless data["key"] == key
    at = File.mtime(path)
    found = data["gems"].map do |h|
      g = GemFound.new(h["name"].to_s)
      h.each { |k, v| g.instance_variable_set("@#{k}", v) if g.respond_to?(k) }
      g
    end
    fresh = found.all? do |g|
      (g.dir.empty? || Dir.exist?(g.dir)) && (g.spec.empty? || (File.file?(g.spec) && File.mtime(g.spec) <= at)) &&
        (g.lowered_dir.empty? || Dir.exist?(g.lowered_dir))
    end
    fresh ? found : nil
  rescue JSON::ParserError, SystemCallError, NoMethodError, TypeError
    nil
  end

  #: (String, Array[String], String, Array[RuspCLI::GemFound]) -> void
  def self.gems_resolution_save(root, groups, key, found)
    require "json"
    gems = found.map { |g| g.instance_variables.to_h { |iv| [iv.to_s.delete_prefix("@"), g.instance_variable_get(iv)] } }
    mkdir_p(File.join(root, gen_dir))
    File.write(gems_resolution_file(root, groups), JSON.generate({ "key" => key, "gems" => gems }))
  rescue SystemCallError
    nil
  end

  # A single-file app's integrations: those its Gemfile names, with their
  # dependencies, in load order.
  def self.gems_single_integrations(root, src)
    all = integrations
    order = all.first(0)
    $rusp_cli_forced_int.each do |n|
      it = gems_integration_named(n, root)
      integration_add(all, order, it, 0, src) unless it.nil?
    end
    order
  end

  # One integration's manifest lines (what integrations_requires writes).
  def self.gems_integration_lines(it, src)
    out = +""
    it.needs.each do |n|
      out << "require_relative #{File.join(RUSP_HOME, "lib/rusp", n[0]).dump}\n" if n[1].empty? || src.match?(Regexp.new(n[1]))
    end
    it.files.each do |f|
      next unless f[1].empty? || src.match?(Regexp.new(f[1]))
      out << "require_relative #{File.join(it.dir, f[0].sub(/\.rb\z/, "")).dump}\n"
    end
    out
  end

  # integrations_requires' last line: the telemetry wrappers of a full
  # app's gems and integrations (after both are loaded).
  #: (String, bool) -> String
  def self.gems_telemetry_late(src, uses_db)
    return "" unless $rusp_cli_gem_tm
    ints = integrations_used(src).reject { |i| i.database == "yes" && !uses_db }
    gems_telemetry(Dir.pwd, $rusp_cli_gem_found, ints, src)
  end

  # ---- database adapters ----------------------------------------------------------

  # The gem names of root's Gemfile (every group), "" when it has none.
  #: (String) -> Array[String]
  def self.gems_gemfile_names(root)
    path = File.join(root, "Gemfile")
    out = [""].first(0)
    return out unless File.exist?(path)
    gems_parse_gemfile(File.read(path), root).each { |d| out << d.name unless d.name.empty? || out.include?(d.name) }
    out
  end

  # The adapter families the app's databases use: config/database.yml's
  # `adapter:` lines (every environment and named database; an entry without
  # one is SQLite, as is an app with models or migrations and no file).
  #: (String) -> Array[String]
  def self.gems_adapter_families(root)
    out = [""].first(0)
    yml = File.join(root, "config/database.yml")
    if File.exist?(yml)
      src = File.read(yml)
      (src.scan(/^\s*adapter:\s*["']?([\w-]+)/) + src.scan(/^\s*url:\s*["']?([a-z][\w+-]*):\/\//)).each do |m|
        f = db_adapter_family(m[0].to_s)
        out << f unless out.include?(f)
      end
      out << "sqlite3" if out.empty?
    elsif !Dir.glob(File.join(root, "app/models/**/*.rb")).empty? || !Dir.glob(File.join(root, "db/migrate/*.rb")).empty?
      out << "sqlite3"
    end
    out
  end

  # The adapter gem of an adapter family ("" for none).
  #: (String) -> String
  def self.gems_adapter_gem(family)
    ADAPTER_GEMS.each { |a| return a[1].to_s if a[0] == family }
    ""
  end

  # database.yml (or the default SQLite) against the Gemfile: one line per
  # adapter the app uses whose gem the Gemfile does not name, and per
  # database driver gem (sqlite3, pg, mysql2, trilogy) whose line the Rusp
  # adapter gem replaces. Empty when they agree. (`rusp check` calls it.)
  #: (String) -> Array[String]
  def self.gems_adapter_check(root)
    problems = [""].first(0)
    names = gems_gemfile_names(root)
    gems_adapter_families(root).each do |f|
      g = gems_adapter_gem(f)
      next if g.empty? || names.include?(g)
      where = File.exist?(File.join(root, "config/database.yml")) ? "config/database.yml uses #{f}" : "the app's database is SQLite (the default)"
      problems << "#{where}, but the Gemfile has no gem \"#{g}\": add it (rusp gems:check --fix adds it)"
    end
    DRIVER_GEMS.each do |d|
      next unless names.include?(d[0])
      problems << "the Gemfile names #{d[0]}, a C extension Spinel cannot compile: gem \"#{d[1]}\" takes its place (rusp gems:check --fix replaces the line)"
    end
    # Rusp's tools: a mount line (or the app's use of rusp_auth) whose gem is missing (cli/modules.rb)
    tool_gems_missing.each { |t| problems << "#{t[1]}, but the Gemfile has no gem \"#{t[0]}\": add it (rusp gems:check --fix adds it)" } if root == Dir.pwd
    DEV_GEMS.each do |d|
      next unless names.include?(d[0])
      problems << if d[1].empty?
                    "the Gemfile names #{d[0]}: not needed, rusp server reloads on save (rusp gems:check --fix removes the line)"
                  else
                    "the Gemfile names #{d[0]}: gem \"#{d[1]}\" does that job for a Rusp app (rusp gems:check --fix replaces the line)"
                  end
    end
    problems
  end

  # Fixes what gems_adapter_check reports: replaces the driver gem lines with
  # their Rusp adapter gem and the development gems with Rusp's (DEV_GEMS; a
  # line whose replacement is already there goes), adds the missing adapter gem lines (writing the
  # Gemfile when there is none). Answers what it changed, one line each.
  # (`rusp check --fix` calls it.)
  #: (String) -> Array[String]
  def self.gems_adapter_fix(root)
    done = [""].first(0)
    path = File.join(root, "Gemfile")
    src = File.exist?(path) ? File.read(path) : ""
    out = +""
    have = gems_gemfile_names(root)
    src.each_line do |line|
      m = line.match(/\A(\s*)gem\s*\(?\s*["']([\w-]+)["'][^\n]*?(\s*#.*)?$/)
      gn = m.nil? ? "" : m[2].to_s
      repl = m.nil? ? nil : (DRIVER_GEMS.find { |d| d[0] == gn } || DEV_GEMS.find { |d| d[0] == gn })
      if repl.nil?
        out << line
      elsif repl[1].empty?
        done << "Gemfile: removed gem \"#{repl[0]}\" (rusp server reloads on save)"
      elsif have.include?(repl[1])
        done << "Gemfile: removed gem \"#{repl[0]}\" (gem \"#{repl[1]}\" is there)"
      else
        # (a group: option stays on the line)
        grp = line[/,\s*(groups?:\s*(\[[^\]]*\]|:\w+))/, 1].to_s
        out << "#{m[1]}gem \"#{repl[1]}\"#{grp.empty? ? "" : ", " + grp}\n"
        have << repl[1]
        done << "Gemfile: gem \"#{repl[0]}\" -> gem \"#{repl[1]}\""
      end
    end
    names = gems_parse_gemfile(out, root).map { |d| d.name }
    gems_adapter_families(root).each do |f|
      g = gems_adapter_gem(f)
      next if g.empty? || names.include?(g)
      out << "\n" unless out.empty? || out.end_with?("\n")
      out << "gem \"#{g}\"\n"
      names << g
      done << "Gemfile: added gem \"#{g}\" (the #{f} adapter)"
    end
    if root == Dir.pwd && File.exist?(path)
      tool_gems_missing.each do |t|
        next if names.include?(t[0])
        out << "\n" unless out.empty? || out.end_with?("\n")
        out << (t[0] == "rusp_mail" ? "gem \"rusp_mail\", group: :development\n" : "gem \"#{t[0]}\"\n")
        names << t[0]
        done << "Gemfile: added gem \"#{t[0]}\" (#{t[1]})"
      end
    end
    File.write(path, out) unless done.empty?
    done
  end

  $rusp_cli_new_database = "" # rusp new --database=...

  # The adapter family `rusp new --database=NAME` asks for (SQLite by default).
  #: () -> String
  def self.gems_new_database_family
    case $rusp_cli_new_database
    when "", "sqlite", "sqlite3" then "sqlite3"
    when "postgresql", "postgres", "pg" then "postgresql"
    when "mysql", "mysql2", "trilogy", "mariadb" then "mysql2"
    else die("rusp new --database=#{$rusp_cli_new_database}: sqlite3 (the default), postgresql or mysql")
    end
  end

  # config/database.yml of a new PostgreSQL or MySQL app: the server from
  # the environment (DATABASE_URL, when set, overrides every entry).
  #: (String, String) -> String
  def self.gems_database_yml(family, name)
    pg = family == "postgresql"
    v = pg ? "PG" : "MYSQL_"
    db = underscore(name)
    y = +"# The database of each environment; DATABASE_URL, when set, overrides it.\n"
    y << "default: &default\n  adapter: #{pg ? "postgresql" : "mysql2"}\n"
    y << "  host: <%= ENV.fetch(\"#{v}HOST\", \"127.0.0.1\") %>\n"
    y << "  username: <%= ENV.fetch(\"#{pg ? "PGUSER" : "MYSQL_USER"}\", \"#{pg ? "postgres" : "root"}\") %>\n"
    y << "  password: <%= ENV[\"#{pg ? "PGPASSWORD" : "MYSQL_PASSWORD"}\"] %>\n"
    %w[development test production].each { |e| y << "\n#{e}:\n  <<: *default\n  database: #{db}_#{e}\n" }
    y
  end

  # Is the adapter of family compiled into this build? When the Gemfile
  # names its gem, or RUSP_DB_ADAPTERS does. A database.yml that uses it
  # without either stops the build with the line to add; SQLite stays in
  # the core for now, so for it a note is enough.
  #: (String, Array[String]) -> bool
  def self.gems_adapter_compiled?(family, db_adapters)
    g = gems_adapter_gem(family)
    return true if gems_gemfile_names(Dir.pwd).include?(g)
    return true if ENV["RUSP_DB_ADAPTERS"].to_s.split(",").any? { |a| db_adapter_family(a.strip) == family }
    return false unless db_adapters.include?(family)
    if family == "sqlite3"
      status("note", "the app's database is SQLite: add gem \"rusp_sqlite\" to the Gemfile (rusp gems:check --fix adds it)")
      return true
    end
    die("config/database.yml uses #{family}, but the Gemfile has no gem \"#{g}\": add it (rusp gems:check --fix adds it)")
    false
  end

  # ---- development gems ------------------------------------------------------------

  # The directory of the first-party development gem g (rusp_console,
  # rusp_linter) when the app's Gemfile names it, in any
  # group; "" when it does not. Named but not installed: stops with how to
  # get it.
  #: (String) -> String
  def self.gems_dev_tool(g)
    return "" unless gems_gemfile_names(Dir.pwd).include?(g)
    it = gems_integration_named(g.delete_prefix("rusp_"), Dir.pwd)
    die(missing_gem_message(g, "the Gemfile names it")) if it.nil?
    it.dir
  end

  # How to turn a development gem on, for the messages of the commands that need it.
  #: (String) -> String
  def self.gems_dev_hint(g)
    "add it to the Gemfile's development group, then run `bundle install`:\n\n  group :development do\n    gem \"#{g}\", \"#{RUSP_VERSION}\"\n  end\n"
  end

  # ---- rusp build --report ------------------------------------------------------

  # `rusp build [APP.rb [-o OUT]] --report`: the release build, then the
  # size each part of the program adds. Method: Spinel's --profile build of
  # the same program (same C, -O2, not stripped: the release binary keeps
  # no local symbols) and its symbol map (C function -> Ruby file); each
  # function's size is the distance to the next symbol in `nm -n`. Code
  # Spinel inlined into a caller counts for the caller; data and strings
  # are not attributed.
  #: (Array[String]) -> void
  def self.gems_build_report(argv)
    args = argv.reject { |a| a == "--report" }
    out = ""
    src = ""
    if args[1].to_s.end_with?(".rb")
      o = args.index("-o")
      out = build_single(args[1].to_s, o ? args[o + 1].to_s : "")
      src = out + ".main.rb"
    else
      out = build
      src = "#{gen_dir}/main.rb"
      say "       tools  (config/routes.rb mounts)\n" + modules_report_lines.join("\n") # cli/modules.rb
    end
    dir = File.join(File.dirname(src), "report")
    mkdir_p(dir)
    prof = File.join(dir, File.basename(out) + "-profile")
    status("report", "profile build (unstripped, for symbol sizes) -> #{prof}")
    $rusp_cli_spinel_extra = ["--profile"]
    ok = spinel_compile(src, prof, false)
    $rusp_cli_spinel_extra = [""].first(0)
    die("the profile build failed (above)") unless ok
    map = prof + ".symbols.json"
    die("Spinel wrote no symbol map (#{map})") unless File.exist?(map)
    say gems_size_table(out, prof, map, $rusp_cli_gem_found)
    say folded_report($rusp_cli_folded)
  end

  # Why a binary is smaller: the framework parts detection left out of it.
  FOLDED_WHY = {
    "RUSP_WEBSOCKETS" => "WebSockets: no cable in the app",
    "RUSP_SEARCH" => "full-text search: no searchable model or fts5 table",
    "RUSP_ASSET_EXTRAS" => "asset extras: none used",
    "RUSP_SUPERVISION_TREE" => "supervision tree: the app declares no child, group or step",
    "RUSP_TEMPLATES" => "templates: none in the app (render plain:, json:, html: only)",
    "RUSP_SESSIONS" => "cookies, session, flash and CSRF tokens: none used",
    "RUSP_UPLOADS" => "multipart bodies and uploads: none used (a multipart request is a 400)",
    "RUSP_DB_TASKS" => "migrations and db: commands: in the -tasks binary"
  }

  #: (Array[String]) -> String
  def self.folded_report(names)
    return "\nLeft out by detection: nothing (every framework part is in)\n" if names.empty?
    out = +"\nLeft out by detection (RUSP_<PART>=1 forces one in; docs/settings.md):\n"
    names.uniq.each { |n| out << "  #{n.ljust(22)} #{FOLDED_WHY[n] || "not used by the app"}\n" }
    out
  end

  # The report's table (see gems_build_report).
  #: (String, String, String, Array[RuspCLI::GemFound]) -> String
  def self.gems_size_table(out, prof, map, found)
    files = {} # C symbol -> Ruby file
    prefixes = {} # "sp_Presenter_" -> a Ruby file of that class
    File.read(map).each_line do |line|
      m = line.match(/"c":"([^"]+)".*?"ruby":"([^"]*)".*?"file":"([^"]*)"/)
      next if m.nil?
      files[m[1].to_s] = m[3].to_s
      cls = m[2].to_s.split(/[#.]/).first.to_s.split("::").last.to_s
      prefixes["sp_" + cls + "_"] = m[3].to_s unless cls.empty?
    end
    syms = [["", ""]].first(0) # [address hex, name]
    capture(["nm", "-n", prof]).each_line do |line|
      m = line.chomp.match(/\A([0-9a-f]+) [tT] _?(\S+)\z/)
      syms << [m[1].to_s, m[2].to_s] if m
    end
    groups = [""].first(0)
    sizes = [0].first(0)
    pkgs = File.join(File.dirname(spinel_bin), "packages") + "/"
    lib = File.join(RUSP_HOME, "lib") + "/"
    ints = integrations
    total = 0
    syms.each_with_index do |sy, k|
      nxt = syms[k + 1]
      next if nxt.nil?
      size = nxt[0].to_s.to_i(16) - sy[0].to_s.to_i(16)
      next if size <= 0
      name = sy[1].to_s
      file = files[name].to_s
      if file.empty? && name.start_with?("sp_")
        prefixes.each { |pre, f| file = f if file.empty? && name.start_with?(pre) }
      end
      group = "C with no Ruby file: Spinel's runtime, glue, Rusp's C, SQLite"
      unless file.empty?
        group = "app"
        group = "Rusp (lib/)" if file.start_with?(lib)
        ints.each do |it|
          next unless file.start_with?(it.dir + "/")
          group = "integration #{it.name}"
          group += " (gem rusp_#{it.name})" if it.dir.start_with?(File.join(RUSP_HOME, "gems") + "/")
        end
        group = "Spinel packages (" + file.delete_prefix(pkgs).split("/").first.to_s + ")" if file.start_with?(pkgs)
        best = 0
        found.each do |g|
          if !g.dir.empty? && file.start_with?(g.dir + "/") && g.dir.length > best
            best = g.dir.length
            group = "gem #{g.name} #{g.version}"
          end
        end
      end
      i = groups.index(group)
      if i.nil?
        groups << group
        sizes << size
      else
        sizes[i] += size
      end
      total += size
    end
    t = +"size report for #{out}: #{gems_bytes(File.size(out))} (release binary)\n"
    t << "  code by origin, from #{prof} (Spinel --profile: the same program, not stripped) and its symbol map:\n"
    order = (0...groups.length).to_a.sort { |a, b| sizes[b] <=> sizes[a] }
    found.each do |g|
      label = "gem #{g.name} #{g.version}"
      next if groups.include?(label)
      groups << label
      sizes << 0
      order << groups.length - 1
    end
    order.each do |i|
      pct = total > 0 ? (sizes[i] * 1000 / total) / 10.0 : 0.0
      t << "    #{groups[i].ljust(52)} #{gems_bytes(sizes[i]).rjust(10)}  #{pct}%\n"
    end
    t << "    #{"code total".ljust(52)} #{gems_bytes(total).rjust(10)}\n"
    t << "  (inlined code counts for its caller: a gem's small methods can show as the app's; the rest of the binary is data, strings and tables)\n"
    t
  end

  #: (Integer) -> String
  def self.gems_bytes(n)
    return "#{n} B" if n < 1024
    return "#{(n / 1024.0).round(1)} KB" if n < 1024 * 1024
    "#{(n / 1024.0 / 1024.0).round(2)} MB"
  end

  # ---- telemetry: time per gem -----------------------------------------------------

  # Is per-gem time compiled in? `gems true|false` in config/telemetry.rb,
  # else RUSP_GEM_TELEMETRY=1/0, else when the build has telemetry on
  # (a development build, or `enabled`, `dashboard` or `prometheus true`).
  #: (String, bool) -> bool
  def self.gems_telemetry_wanted?(mode, dev)
    e = ENV["RUSP_GEM_TELEMETRY"].to_s
    cfg = File.exist?(telemetry_config_file) ? telemetry_config[0] : { "gems" => "" }
    return cfg["gems"] == "true" if cfg["gems"].to_s != ""
    return e == "1" unless e.empty?
    return false if mode != "app"
    dev || cfg["enabled"] == "true" || cfg["dashboard"] == "true" || cfg["prometheus"] == "true"
  end

  # tmp/rusp/gem_telemetry.rb: a wrapper module per instrumented class,
  # prepended, whose methods time the gem's own (bare `super`, the same
  # parameters) -- plain Ruby, no metaprogramming at run time. Covered:
  # public instance methods of the gem's classes and singleton methods
  # (`def self.x`, `class << self`) of its classes and modules, in the files
  # its entry file loads, for gems the manifest requires. Not covered:
  # instance methods of modules (mixins), methods Ruby calls by itself
  # (to_s, ==, each, ...), operators, setters, and signatures this reader
  # cannot copy safely (a default naming a constant, `...`, several lines).
  # Answers the manifest line ("" when nothing is instrumented).
  def self.gems_telemetry(root, found, ints, src)
    roots = gems_roots(found)
    entries = [""].first(0)
    found.each do |g|
      next if g.bundled || g.dir.empty? || gems_autorequire(g).empty?
      e = gems_entry_file(g)
      entries << e unless e.empty?
    end
    # [file, owner label, "gem"/"integration"]
    files = [["", "", ""]].first(0)
    unless entries.empty?
      gems_reachable(entries, roots).each do |f|
        owner = found.find { |g| !g.dir.empty? && f.start_with?(g.dir + "/") }
        files << [f, owner.name, "gem"] unless owner.nil?
      end
    end
    ints.each do |it|
      # (not the database adapters: their time is the db spans', and a
      # wrapper per protocol call would sit on every query's path)
      next unless it.adapter.empty?
      it.files.each do |fl|
        next unless fl[1].empty? || src.match?(Regexp.new(fl[1]))
        files << [File.join(it.dir, fl[0].to_s), "rusp_" + it.name, "integration"]
      end
    end
    return "" if files.empty?
    core = ints.empty? ? [""].first(0) : gems_core_names
    names = [""].first(0)
    code = +""
    k = 0
    files.each do |fo|
      f = fo[0].to_s
      next unless File.file?(f)
      gi = names.index(fo[1].to_s)
      if gi.nil?
        names << fo[1].to_s
        gi = names.length - 1
      end
      gems_methods_of(f).each do |cls|
        # an integration's reopening of a core class or of Rusp itself is not its own namespace
        next if fo[2] == "integration" && (cls[0] == "Rusp" || core.include?(cls[0].to_s.split("::").last.to_s))
        # cls: [class name, "class"/"module", "i"/"s", "sig\nsig..."]
        sigs = cls[3].to_s.split("\n").reject { |x| x.empty? }
        next if sigs.empty?
        k += 1
        mod = "RuspGemTm#{k}"
        code << "module #{mod}\n"
        sigs.each do |sig|
          code << "  def #{sig}\n    rusp_gem_t__ = Rusp::GemTelemetry.enter(#{gi})\n    begin\n      super\n" \
                  "    ensure\n      Rusp::GemTelemetry.leave(#{gi}, rusp_gem_t__)\n    end\n  end\n\n"
        end
        code << "end\n"
        if cls[2] == "i"
          code << "#{cls[0]}.prepend(#{mod})\n\n"
        else
          code << "class << #{cls[0]}\n  prepend #{mod}\nend\n\n"
        end
      end
    end
    return "" if k == 0
    head = +"# Generated by `rusp build` (cli/gems.rb): time per gem for telemetry. Do not edit.\n"
    head << "require_relative #{File.join(RUSP_HOME, "lib/rusp").dump}\n" # (a single-file app loads it after its gems)
    head << "require_relative #{File.join(RUSP_HOME, "lib/rusp/telemetry/gems").dump}\n"
    head << "Rusp::GemTelemetry.setup([#{names.map { |n| n.dump }.join(", ")}])\n\n"
    mkdir_p(File.join(root, gen_dir))
    path = File.join(root, gen_dir, "gem_telemetry.rb")
    File.write(path, head + code)
    status("telemetry", "time per gem: #{k} class#{k == 1 ? "" : "es"} of #{names.join(", ")} instrumented (tmp/rusp/gem_telemetry.rb)") unless $rusp_cli_interpreted # (said by rusp build)
    "require_relative #{path.dump}\n"
  end

  $rusp_cli_core_names = [""].first(0)

  # The class and module names Rusp's core lib defines (integrations
  # left out), last segment only: an integration file that reopens one is
  # not wrapped.
  #: () -> Array[String]
  def self.gems_core_names
    if $rusp_cli_core_names.empty?
      ip = File.join(RUSP_HOME, "lib/rusp/integrations") + "/"
      Dir.glob(File.join(RUSP_HOME, "lib/**/*.rb")).sort.each do |f|
        next if f.start_with?(ip)
        File.read(f).scan(/^\s*(?:class|module)\s+(?:[\w:]*::)?([A-Z]\w*)/).each do |m|
          n = m[0].to_s
          $rusp_cli_core_names << n unless $rusp_cli_core_names.include?(n)
        end
      end
    end
    $rusp_cli_core_names
  end

  GEMS_TM_SKIP = %w[new allocate initialize method_missing respond_to_missing? respond_to? to_s inspect hash eql? equal? coerce to_str to_ary
                    to_a to_h to_hash to_proc to_i to_f to_sym each initialize_copy initialize_dup initialize_clone included
                    extended inherited prepended method_added freeze dup clone class instance_of? is_a? kind_of? frozen? nil?
                    send public_send __send__ object_id instance_variable_get instance_variable_set]

  # The classes and modules of one file with the methods telemetry wraps:
  # [name, kind, "i" (instance) or "s" (singleton), signatures joined by
  # "\n"]. Read by indentation: a class/module at the top level starts in
  # column 0, a nested one deeper, and its `end` is at its own column.
  #: (String) -> Array[Array[String]]
  def self.gems_methods_of(file)
    out = [["", "", "", ""]].first(0)
    stack = [["", "", "", ""]].first(0) # [indent, kind ("class"/"module"/"sclass"/"skip"), full name, visibility]
    seen = [""].first(0)                # "Name i meth" already taken (a second def of a name drops both)
    dups = [""].first(0)
    defs = [["", "", ""]].first(0)      # [class name, "i"/"s", sig] in order
    kinds = [["", ""]].first(0)         # [class name, kind]
    def_indent = -1
    heredoc = ""
    File.read(file).each_line do |line|
      if !heredoc.empty?
        heredoc = "" if line.strip == heredoc
        next
      end
      break if line.start_with?("__END__")
      code = gen_strip_comment(line.chomp)
      next if code.strip.empty?
      hm = code.match(/<<[~-]?(["']?)([A-Z_][A-Z0-9_]*)\1/)
      heredoc = hm[2].to_s if hm && !code.match?(/\w\s*<<\s*[A-Z]/)
      indent = code.length - code.lstrip.length
      st = code.strip
      if def_indent >= 0
        def_indent = -1 if indent <= def_indent && st.match?(/\Aend\b/)
        next
      end
      top = stack.last
      if !top.nil? && indent == top[0].to_i && st.match?(/\A(end\b|[}\])])/)
        stack.pop
        next
      end
      if (cm = st.match(/\A(class|module)\s+(::)?([A-Z][\w:]*)\s*(<\s*[\w:]+\s*)?\z/))
        parent_ok = top.nil? ? indent == 0 : (indent > top[0].to_i && top[1] != "skip" && top[1] != "sclass")
        name = cm[3].to_s
        name = top[2].to_s + "::" + name if !top.nil? && cm[2].to_s.empty? && parent_ok
        stack << [indent.to_s, parent_ok ? cm[1].to_s : "skip", name, "public"]
        kinds << [name, cm[1].to_s] if parent_ok && kinds.none? { |x| x[0] == name }
        next
      end
      if st.match?(/\Aclass\s*<<\s*self\z/)
        stack << [indent.to_s, top.nil? || top[1] == "skip" ? "skip" : "sclass", top.nil? ? "" : top[2].to_s, "public"]
        next
      end
      if st.match?(/\A(class|module)\b/) || st.match?(/\A(if|unless|while|until|case|begin)\b/) || st.match?(/\b(do|\{)\s*(\|[^|]*\|)?\z/)
        # some other block: whatever it holds is not a plain definition
        stack << [indent.to_s, "skip", "", "public"] unless st.match?(/\bend\z/)
        next
      end
      next if top.nil? || top[1] == "skip"
      if st.match?(/\A(private|protected|public)\z/)
        top[3] = st
        next
      end
      if st.match?(/\Amodule_function\b/)
        top[1] = "skip" # module functions: copies on both sides, not wrapped
        next
      end
      dm = st.match(/\A(private\s+|protected\s+|public\s+)?def\s+(self\.)?([a-z_]\w*[?!]?)(.*)\z/)
      if st.start_with?("def ") && dm.nil?
        def_indent = indent unless st.match?(/\bend\z/) || st.match?(/\)\s*=[^=~]|\A\s*def\s+[\w.?!]+\s+=\s/)
        next
      end
      next if dm.nil?
      vis = dm[1].to_s.strip
      vis = top[3].to_s if vis.empty?
      single = !dm[2].to_s.empty? || top[1] == "sclass"
      meth = dm[3].to_s
      rest = dm[4].to_s
      endless = rest.match?(/\A(\([^)]*\))?\s*=[^=~]/) || rest.match?(/\A\s+=\s/)
      oneline = rest.match?(/;\s*end\z/) || rest.match?(/\bend\z/)
      def_indent = indent unless endless || oneline
      next if vis != "public" && !single
      next if GEMS_TM_SKIP.include?(meth)
      next if !single && top[1] != "class" # instance methods of modules are mixins: not wrapped
      params = ""
      if rest.start_with?("(")
        inner = gen_balanced(rest, 0)
        next unless rest.start_with?("(" + inner + ")")
        params = "(" + inner + ")"
      elsif !rest.strip.empty? && !rest.strip.start_with?(";") && !endless
        next # `def m a, b` without parentheses
      end
      next if params.include?("...") || gems_strip_strings(params).match?(/=\s*[^,)]*[A-Z]/)
      key = "#{top[2]} #{single ? "s" : "i"} #{meth}"
      if seen.include?(key)
        dups << key
        next
      end
      seen << key
      defs << [top[2].to_s, single ? "s" : "i", meth + params]
    end
    kinds.each do |kn|
      ["i", "s"].each do |side|
        next if side == "i" && kn[1] != "class"
        sigs = [""].first(0)
        defs.each do |d|
          next unless d[0] == kn[0] && d[1] == side
          meth = d[2].to_s[/\A[\w?!]+/].to_s
          next if dups.include?("#{kn[0]} #{side} #{meth}")
          sigs << d[2].to_s
        end
        out << [kn[0], kn[1], side, sigs.join("\n")] unless sigs.empty?
      end
    end
    out
  end
end
