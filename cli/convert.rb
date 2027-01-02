# rusp convert SRC DEST [--force] [--no-check]   (alias: rusp migrate-from-rails)
#
# Turns an app in the conventional layout (app/, config/, db/, lib/,
# public/, test/) into a Rusp app in a new directory. SRC is only read.
#
#   1. DEST starts as the app `rusp new` writes (convert_fresh_app);
#   2. each file of SRC is copied, rewritten, or left out with a reason
#      (convert_skip_reason, convert_transform): the app's own code and
#      data are kept, files only an interpreter-based stack reads are not;
#   3. mechanical rewrites only, never application logic: the settings
#      files keep the settings Rusp has (CONFIG_SETTINGS), framework
#      require lines go, script commands name `rusp` (migrations keep their
#      Migration[x.y] tag, which Rusp accepts);
#   4. the Gemfile keeps gems Spinel compiles (the gems:check resolver and
#      probe), drops the ones Rusp has built in and comments out the rest
#      with a `# rusp:` note (convert_gemfile);
#   5. `rusp build` runs on the result (convert_check) and its problems,
#      with what the scans found, go to CONVERSION.md and the terminal.
require_relative "convert_devise" # (a Devise app: Rusp's authentication in its place)
require_relative "convert_pagy" # (Pagy's calls as Rusp's pagination)
require_relative "convert_components" # (ViewComponent's components as Rusp's)
require_relative "convert_rspec" # (RSpec specs as Minitest tests, FactoryBot's factories as Rusp's)

module RuspCLI
  # What the conversion did, for CONVERSION.md and the summary.
  $cv_copied = [""].first(0)                  # paths copied as they are
  $cv_rewritten = [["", ""]].first(0)         # [path, what changed]
  $cv_left = [["", ""]].first(0)              # [path, why it was left out]
  $cv_rusp = [["", ""]].first(0)              # [path, why Rusp's own version is kept]
  $cv_gem_kept = [["", ""]].first(0)          # [gem, note]
  $cv_gem_removed = [["", ""]].first(0)       # [gem, what Rusp has instead]
  $cv_gem_builtin = [["", ""]].first(0)       # [gem, Rusp's built-in in its place] (dropped from the Gemfile)
  $cv_gem_dropped = [["", ""]].first(0)       # [gem, why] (no Rusp equivalent: dropped, a manual step)
  $cv_gem_uses = { "" => [""] }               # gem -> the file:line places the app uses it (convert_scan)
  $cv_gem_uses.delete("")
  $cv_gem_replaced = [["", ""]].first(0)      # [gem, what took its place] (database drivers -> Rusp's adapter gems)
  $cv_gem_compat = [["", "", ""]].first(0)    # [gem, first-party gem in its place, its summary] (integration.rusp `replaces`)
  $cv_settings = [["", ""]].first(0)          # [file:line, setting] removed
  $cv_human = [["", "", ""]].first(0)         # [file:line, construct, suggested fix]
  $cv_check = [["", "", ""]].first(0)         # [kind, file:line, message] from the build
  $cv_built = ""                              # "yes", "no", "skipped"
  $cv_notes = [""].first(0)                   # what the transform of the current file changed
  $cv_skip = ""                               # set by a transform that leaves its file out
  $cv_src = ""
  $cv_dest = ""
  $cv_app_globs = [""].first(0)               # app folders the old app adds (Rusp.app_folders globs)
  $cv_app_globs_read = false
  $cv_locale_globs = [""].first(0)            # locale globs of the app's i18n load path
  $cv_locale_globs_read = false
  $cv_vite_out = [""].first(0)                # public/ folders of the old Vite gem's builds
  $cv_vite_out_read = false
  $cv_gone_gems = [""].first(0)               # gems the Gemfile no longer compiles in (removed or dropped)

  # Directories not walked, with the reason (matched against the path relative to SRC).
  CONVERT_SKIP_DIRS = {
    ".git" => "the repository's history; DEST is a new directory (run `git init` there)",
    ".github" => "CI and repository settings for the Ruby toolchain (bin/rusp test runs the tests)",
    ".bundle" => "Bundler's settings: Rusp installs no gems",
    ".kamal" => "Kamal's hooks and secrets: a Rusp app deploys as one binary (docs/deploy.md)",
    ".devcontainer" => "a development container for the Ruby toolchain",
    "node_modules" => "npm packages: Rusp serves app/javascript and vendor/javascript through import maps",
    "tmp" => "run-time scratch files (caches, pids)",
    "log" => "log files",
    "storage" => "run-time data (SQLite databases, uploads): copy it yourself to keep the data",
    "coverage" => "a coverage report",
    "public/assets" => "files precompiled by the asset pipeline: Rusp fingerprints and embeds app/assets itself",
    "public/packs" => "files built by a JavaScript bundler",
    "app/assets/builds" => "output of a CSS/JS bundler build",
    "app/views/pwa" => "progressive web app templates: Rusp compiles HTML, text and Turbo Stream templates; a manifest or service worker goes in public/",
    "db/cache_migrate" => "Solid Cache's tables: Rusp creates its cache table itself",
    "db/queue_migrate" => "Solid Queue's tables: Rusp creates its job tables itself",
    "db/cable_migrate" => "Solid Cable's tables: Rusp creates its broadcast table itself",
    "lib/templates" => "templates for the interpreter's generators (rusp generate has its own)",
    "lib/generators" => "generators for the interpreter's command line",
    "spec" => "RSpec specs, converted to Minitest tests in test/ (rusp convert --to-minitest)"
  }

  # Files left out, with the reason.
  CONVERT_SKIP_FILES = {
    "config.ru" => "the binary is the server",
    "Rakefile" => "tasks run through rusp: `rusp tasks`, `rusp task NAME` (lib/tasks)",
    "Gemfile.lock" => "pins the old bundle; Rusp resolves the kept gems from the local install (a lock file is optional)",
    ".ruby-version" => "no interpreter version: Spinel compiles the app",
    ".tool-versions" => "no interpreter version: Spinel compiles the app",
    ".node-version" => "no Node.js needed for import maps",
    ".rubocop.yml" => "a linter of the interpreter's toolchain",
    ".rubocop_todo.yml" => "a linter of the interpreter's toolchain",
    ".gitattributes" => "git attributes of the old repository",
    ".env.erb" => "an ERB template for .env: Rusp reads a plain .env in development",
    ".pumaenv" => "Puma's environment: the binary is the server",
    "Procfile" => "process list for Puma and job workers: the binary runs the web server and the job workers",
    "Procfile.dev" => "process list for a development server: bin/dev runs `rusp server`",
    "package.json" => "a JavaScript bundler setup: Rusp serves import maps, or builds a Vite frontend (docs/views-and-frontend.md)",
    "yarn.lock" => "npm lock file (see package.json)",
    "package-lock.json" => "npm lock file (see package.json)",
    "bun.lockb" => "npm lock file (see package.json)",
    "bun.lock" => "npm lock file (see package.json)",
    "app/assets/config/manifest.js" => "the asset pipeline's manifest: Rusp serves every file under app/assets",
    "bin/rails" => "bin/rusp is the app's command",
    "bin/rake" => "tasks run through bin/rusp",
    "bin/bundle" => "Rusp installs no gems",
    "bin/brakeman" => "a scanner of the gem bundle",
    "bin/bundler-audit" => "a scanner of the gem bundle (rusp gems:check checks the Gemfile)",
    "bin/rubocop" => "a linter of the interpreter's toolchain",
    "bin/thrust" => "an HTTP proxy for an app server; the binary serves directly",
    "bin/importmap" => "import maps are config/importmap.rb, read by rusp build",
    "bin/jobs" => "the job runner is part of the binary",
    "bin/vite" => "the command of the old stack's Vite gem: `rusp build` runs vite build, `rusp server` Vite's dev server",
    "bin/kamal" => "Kamal's command: a Rusp app deploys as one binary (docs/deploy.md)",
    "bin/docker-entrypoint" => "the entrypoint of a Ruby image; Rusp's Dockerfile runs the binary",
    "bin/ci" => "a CI runner script; bin/rusp test runs the tests",
    "bin/spring" => "a preloader: nothing is loaded at run time",
    "config/boot.rb" => "rusp build loads the app in its own order",
    "config/environment.rb" => "rusp build loads the app in its own order",
    "config/puma.rb" => "the binary is the server (RUSP_WORKERS, PORT: docs/deploy.md)",
    "config/spring.rb" => "a preloader: nothing is loaded at run time",
    "config/bootsnap.rb" => "a load-time cache: nothing is loaded at run time",
    "config/bundler-audit.yml" => "a scanner of the gem bundle",
    "config/brakeman.ignore" => "a scanner of the gem bundle",
    "config/ci.rb" => "a CI runner's configuration",
    "config/deploy.yml" => "Kamal's configuration: a Rusp app deploys as one binary (docs/deploy.md)",
    "config/recurring.yml" => "Solid Queue's recurring jobs: Rusp's are config/schedule.rb (docs/jobs.md)",
    "db/cache_schema.rb" => "Solid Cache's schema: Rusp creates its cache table itself",
    "db/queue_schema.rb" => "Solid Queue's schema: Rusp creates its job tables itself",
    "db/cable_schema.rb" => "Solid Cable's schema: Rusp creates its broadcast table itself",
    "db/structure.sql" => "an SQL dump: Rusp builds the schema from db/migrate (and db/schema.rb)",
    "public/406-unsupported-browser.html" => "served for a browser-version gate Rusp does not have",
    "test/test_helper.rb.orig" => "a backup file"
  }

  # Initializers that configure parts Rusp does not have, by name.
  CONVERT_SKIP_INITIALIZERS = {
    "assets.rb" => "asset versions and paths: Rusp fingerprints each file by its content",
    "inflections.rb" => "no inflection rules setting",
    "permissions_policy.rb" => "no Permissions-Policy setting",
    "cors.rb" => "CORS is Rusp.cors (docs/app-services.md)",
    "content_security_policy.rb" => "the policy DSL: Rusp's is `Rusp.content_security_policy \"...\"`",
    "session_store.rb" => "the cookie session is built in (config.session_expire_after, config.session_secure)",
    "wrap_parameters.rb" => "parameters are not wrapped",
    "mime_types.rb" => "no MIME type registry",
    "backtrace_silencers.rb" => "no backtrace cleaner",
    "application_controller_renderer.rb" => "no renderer defaults",
    "cookies_serializer.rb" => "cookies are signed JSON"
  }

  # Framework hooks an initializer may use that have no counterpart:
  # Rusp loads everything when it is built.
  # (to_prepare, after_initialize and on_load blocks are kept: rusp build
  # runs them once the app has loaded; so are requires of a Dir listing,
  # which it expands.)
  CONVERT_HOOKS = [
    ["config.before_initialize", "an initialization hook: put the code in config/application.rb"],
    ["ActiveSupport::Inflector", "no inflection rules setting"],
    ["ActiveStorage::", "configures Active Storage's classes: Rusp::Storage has its own settings (config/storage.yml)"],
    ["ActionText::", "configures Action Text's classes: rich text is built in (docs/views-and-frontend.md)"],
    ["Rails.application.reloader", "no code reloader: rusp server rebuilds"],
    ["Rails.application.executor", "no executor: each request runs to completion"]
  ]

  # Gems Rusp does the job of with nothing to change in the app's code: removed.
  CONVERT_GEMS_REMOVED = {
    "rails" => "", "railties" => "", "activerecord" => "", "actionpack" => "", "actionview" => "",
    "activesupport" => "", "activemodel" => "Rusp::Record's validations and attributes",
    "actioncable" => "", "actionmailer" => "", "actionmailbox" => "inbound mail is built in (Rusp::Mailbox)",
    "actiontext" => "rich text is built in", "activejob" => "", "activestorage" => "",
    "puma" => "", "falcon" => "", "unicorn" => "", "thin" => "", "webrick" => "", "rack" => "", "rackup" => "", "nio4r" => "",
    "thruster" => "the binary serves HTTP itself (compression, caching headers)",
    "bcrypt" => "",
    "propshaft" => "", "sprockets" => "", "sprockets-rails" => "the asset pipeline is built in",
    "importmap-rails" => "", "turbo-rails" => "", "stimulus-rails" => "",
    "solid_cache" => "", "solid_queue" => "", "solid_cable" => "",
    "mission_control-jobs" => "the job monitor is built in (Rusp::Jobs, mounted where Mission Control was)",
    "bootsnap" => "", "spring" => "", "spring-watcher-listen" => "not needed: the app is compiled", "listen" => "",
    "tzinfo-data" => "time zone data for platforms without a zoneinfo database: not needed", "tzinfo" => "",
    "json" => "", "multi_json" => "", "oj" => "", "jbuilder" => "Jbuilder templates are built in: rusp build compiles app/views/**/*.json.jbuilder", "ostruct" => "OpenStruct is built into Spinel (no require needed)",
    "debug" => "a debugger for the interpreter: the binary has none (`rusp console` is a REPL on the app's models)",
    "byebug" => "a debugger for the interpreter: `rusp console` is a REPL on the app's models",
    "pry" => "a REPL for the interpreter: `rusp console`", "pry-rails" => "a REPL for the interpreter: `rusp console`",
    "web-console" => "an in-page console: `rusp console`, and the dashboard at /rusp/dashboard",
    "rubocop" => "a linter of the interpreter's toolchain", "rubocop-rails" => "a linter of the interpreter's toolchain",
    "rubocop-rails-omakase" => "a linter of the interpreter's toolchain", "rubocop-performance" => "a linter of the interpreter's toolchain",
    "rubocop-minitest" => "a linter of the interpreter's toolchain", "standard" => "a linter of the interpreter's toolchain",
    "brakeman" => "a scanner of the interpreter's toolchain", "bundler-audit" => "a scanner of the gem bundle (rusp gems:check checks the Gemfile)",
    "kamal" => "a deploy tool, not app code: a Rusp app deploys as one binary (docs/deploy.md); install Kamal on its own if you use it",
    "capybara" => "", "selenium-webdriver" => "system tests run in process (Rusp::SystemTest), no browser",
    "cuprite" => "system tests run in process (Rusp::SystemTest), no browser", "minitest" => "",
    "rails-controller-testing" => "assigns and assert_template are not needed: rusp test's integration tests",
    "lograge" => "", "dotenv" => "", "dotenv-rails" => "", "rack-mini-profiler" => "", "i18n" => "", "rails-i18n" => "",
    "jsbundling-rails" => "Rusp serves import maps, or builds a Vite frontend (docs/views-and-frontend.md)",
    "vite_rails" => "Vite is built in: rusp build runs vite build and embeds its output, rusp server runs Vite's dev server (config/vite.json is read), the vite_ tag helpers",
    "vite_ruby" => "Vite is built in (rusp build, rusp server, config/vite.json)",
    "vite_plugin_legacy" => "Vite is built in (rusp build, rusp server); legacy builds come from the frontend's own vite.config",
    "cssbundling-rails" => "Rusp serves app/assets as they are, or builds a Vite frontend",
    "tailwindcss-rails" => "Tailwind is built in: rusp build runs the Tailwind CLI on app/assets/tailwind/application.css " \
                           "(or Tailwind 3's application.tailwind.css), rusp server its watcher",
    "tailwindcss-ruby" => "Tailwind is built in (rusp build runs the Tailwind CLI)"
  }

  # Gems whose job Rusp does under its own API (the app's code that calls
  # them needs porting), beyond GEM_ALTERNATIVES: dropped, with the built-in named.
  CONVERT_GEMS_PORTED = {
    "kredis" => "no Redis needed: Rusp.cache, or columns on the model",
    "resque-pool" => "jobs are built in (Rusp jobs; workers run inside the binary)",
    "resque-scheduler" => "recurring jobs are built in (config/schedule.rb)",
    "sidekiq-cron" => "recurring jobs are built in (config/schedule.rb)",
    "avo" => "the admin panel is built in (Rusp::Admin: app/avo/resources are its resources, the routes mount it where Avo was)",
    "activeadmin" => "the admin panel is built in (Rusp::Admin, mounted where ActiveAdmin's routes were; its app/admin pages are not read)",
    "administrate" => "the admin panel is built in (Rusp::Admin; Administrate's dashboards are not read)",
    "rails_admin" => "the admin panel is built in (Rusp::Admin, mounted where RailsAdmin was)",
    "letter_opener" => "mail sent in development is in the dev mailbox (Rusp::Mailbox, /mail)",
    "letter_opener_web" => "mail sent in development is in the dev mailbox (Rusp::Mailbox, mounted where LetterOpenerWeb was)",
    "whenever" => "recurring jobs are built in (config/schedule.rb)",
    "sentry-ruby" => "errors and traces go to Rusp's telemetry (config/telemetry.rb, OTLP export)",
    "sentry-rails" => "errors and traces go to Rusp's telemetry (config/telemetry.rb, OTLP export)",
    "honeybadger" => "errors go to Rusp's telemetry (config/telemetry.rb)",
    "bugsnag" => "errors go to Rusp's telemetry (config/telemetry.rb)",
    "newrelic_rpm" => "traces and metrics are Rusp's telemetry (config/telemetry.rb, Prometheus, OTLP)",
    "geared_pagination" => "pagination is built in (page/per, paginate, the view helper)",

    "dartsass-rails" => "Rusp serves app/assets as they are: compile Sass to app/assets/stylesheets",
    "image_processing" => "",
    "web-push" => "Web Push is built in (Rusp::WebPush, VAPID keys in credentials)",
    "net-http-persistent" => "Rusp's HTTP client (Rusp::HTTP)",
    "faraday" => "Rusp's HTTP client (Rusp::HTTP)", "httparty" => "Rusp's HTTP client (Rusp::HTTP)",
    "rest-client" => "Rusp's HTTP client (Rusp::HTTP)"
  }

  # Constants a gem's API is reached through, where the gem's name does not say.
  CONVERT_GEM_CONSTANTS = {
    "sentry-ruby" => "Sentry", "sentry-rails" => "Sentry", "image_processing" => "ImageProcessing|Vips",
    "ruby-vips" => "Vips", "rqrcode" => "RQRCode", "net-http-persistent" => "Net::HTTP::Persistent",
    "web-push" => "WebPush", "rails_autolink" => "auto_link", "geared_pagination" => "GearedPagination|set_page_and_extract_portion_from",
    "kredis" => "Kredis|kredis_", "mocha" => "Mocha|.stubs(|.expects(", "webmock" => "WebMock|stub_request",
    "resque" => "Resque", "resque-pool" => "Resque", "aws-sdk-s3" => "Aws::S3", "jbuilder" => "Jbuilder",
    "devise" => "Devise|devise|authenticate_user!", "pundit" => "Pundit|authorize|policy_scope",
    "kaminari" => "Kaminari", "pagy" => "Pagy", "sidekiq" => "Sidekiq", "redis" => "Redis", "jwt" => "JWT",
    "nokogiri" => "Nokogiri", "platform_agent" => "PlatformAgent", "faraday" => "Faraday", "httparty" => "HTTParty",
    "ruby_llm" => "RubyLLM", "minitest-mock" => "Minitest::Mock|.stub",
    "activerecord-tenanted" => "ActiveRecord::Tenanted|with_tenant|create_tenant|destroy_tenant|tenant_exist?|current_tenant|tenanted"
  }

  # A command of the old stack's command line, or a rake task, as a rusp command ("" = none).
  CONVERT_COMMANDS = {
    "server" => "server", "s" => "server", "console" => "console", "c" => "console",
    "test" => "test", "t" => "test", "test:all" => "test", "test:system" => "test",
    "db:migrate" => "db:migrate", "db:rollback" => "db:rollback", "db:seed" => "db:seed", "db:reset" => "db:reset",
    "db:version" => "db:version", "db:migrate:status" => "db:status", "db:prepare" => "db:migrate",
    "db:setup" => "db:reset", "db:create" => "db:migrate", "db:schema:load" => "db:migrate",
    "routes" => "routes", "runner" => "runner", "r" => "runner", "generate" => "generate", "g" => "generate",
    "destroy" => "destroy", "d" => "destroy", "credentials:edit" => "credentials:edit", "credentials:show" => "credentials:show",
    "credentials:diff" => "credentials:diff", "credentials:fetch" => "credentials:fetch",
    "assets:precompile" => "build", "about" => "doctor"
  }

  # ---- the command -------------------------------------------------------------

  #: (Array[String]) -> void
  def self.convert_command(args)
    force = args.include?("--force")
    check = !args.include?("--no-check")
    pos = args.reject { |a| a.start_with?("-") }
    die("usage: rusp convert PATH/TO/APP PATH/TO/NEW_APP [--force] [--no-check] [--to-minitest] [--verbose] (rusp convert --help)") if pos.size != 2
    src = File.expand_path(pos[0].to_s)
    dest = File.expand_path(pos[1].to_s)
    die("#{pos[0]}: no such directory") unless Dir.exist?(src)
    # DEST that is an existing directory with files in it (and no --force)
    # is where the new app goes, as with cp and mv: DEST/<the app's name>,
    # or DEST/<name>-rusp when that is the app itself.
    if Dir.exist?(dest) && !Dir.children(dest).empty? && !force
      inside = File.join(dest, File.basename(src))
      inside = File.join(dest, "#{File.basename(src)}-rusp") if inside == src
      pos = [pos[0], File.join(pos[1].to_s, File.basename(inside))]
      dest = inside
    end
    unless File.exist?(File.join(src, "config/routes.rb")) && (File.exist?(File.join(src, "config/application.rb")) || File.exist?(File.join(src, "Gemfile")))
      die("#{pos[0]}: not an app in the conventional layout (no config/routes.rb and config/application.rb)")
    end
    die("the new app's directory must not be the app itself or inside it") if dest == src || dest.start_with?(src + "/")
    die("the new app's directory must not contain the app") if src.start_with?(dest + "/")
    if Dir.exist?(dest) && !Dir.children(dest).empty? && !force
      die("#{pos[1]} exists and is not empty (rusp convert --force writes over its files)")
    end
    die("#{pos[1]} exists and is a file") if File.exist?(dest) && !File.directory?(dest)
    $cv_src = src
    $cv_dest = dest
    $cv_verbose = $rusp_cli_verbose || args.include?("--verbose") || args.include?("-v") # (the rusp command takes --verbose off argv: take_cli_flags)
    $cv_to_minitest = args.include?("--to-minitest") # (RSpec specs as Minitest tests; else rusp test runs spec/ as it is)
    here = Dir.pwd
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    say "Converting #{pos[0]} to a Rusp app in #{pos[1]} (#{pos[0]} is only read)"
    say ""
    convert_step("new", "Writing a new Rusp app") do
      convert_fresh_app(dest)
      own = $rusp_new_skip_tools.include?("auth") ? " --skip-auth` writes it (the app has its own users and sign-in)" : "` writes it"
      "#{pos[1]}, as `rusp new #{File.basename(dest)}#{own}"
    end
    Dir.chdir(here)
    gem_constants = [["", ""]].first(0)
    convert_step("gemfile", "Checking the Gemfile's gems with Spinel (cached after the first time)", true) do
      gem_constants = convert_gemfile(src, dest)
      convert_gemfile_line
    end
    convert_step("copy", "Copying and rewriting the app's files") do
      walked = [""].first(0)
      convert_walk(src, "", walked)
      walked.each { |rel| convert_file(rel) }
      convert_devise(dest) if $cv_devise
      convert_rspec(src, dest) if $cv_to_minitest # (--to-minitest: spec/ -> test/, cli/convert_rspec.rb)
      if !$cv_to_minitest && !Dir.glob(File.join(src, "spec/**/*_spec.rb")).empty?
        $cv_rspec_notes << "spec/ is copied as it is: `rusp test` runs the specs with the installed rspec-core, rspec-expectations and rspec-mocks " \
                           "(rspec-rails', factory_bot's and shoulda's calls come from Rusp); `rusp convert --to-minitest` writes them as Minitest tests instead"
      end
      convert_gem_leftovers(dest, gem_constants)
      convert_tool_gems(dest)
      convert_keep_authentication(dest)
      convert_adapter_gems(dest)
      convert_prune_keeps(dest, "")
      "#{$cv_copied.size + $cv_rewritten.size} files (#{$cv_copied.size} as they were, #{$cv_rewritten.size} rewritten), " \
        "#{$cv_left.size} left out, #{$cv_settings.size} setting#{$cv_settings.size == 1 ? "" : "s"} Rusp does not use removed" +
        $cv_gem_replaced.map { |g| g[0] == "(none)" ? ", gem \"#{g[1][/rusp_\w+/]}\" added" : ", gem \"#{g[0]}\" -> \"#{g[1][/rusp_\w+/]}\"" }.join
    end
    convert_step("scan", "Scanning the code for what Rusp does not have") do
      convert_scan(dest, gem_constants)
      $cv_human.empty? ? "nothing for a human" : "#{$cv_human.size} place#{$cv_human.size == 1 ? "" : "s"} for a human (listed below)"
    end
    if check
      convert_step("build", "Building the converted app (rusp build: Spinel compiles the whole program)", true) do
        convert_check(dest)
        convert_build_line
      end
      if $cv_built == "yes"
        convert_step("boot", "Starting the binary once") do
          convert_boot_check(dest)
          $cv_built == "yes" ? "bin/#{File.basename(dest)} routes: every class loads" : "bin/#{File.basename(dest)} routes: #{$cv_check.last.to_a[2]}"
        end
      end
    else
      $cv_built = "skipped"
    end
    Dir.chdir(here)
    File.write(File.join(dest, "CONVERSION.md"), convert_report_md(pos[0].to_s, pos[1].to_s))
    status("create", File.join(pos[1].to_s, "CONVERSION.md") + " (every file, gem and setting, and why)")
    convert_summary(pos[0].to_s, pos[1].to_s, Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0)
  end

  $cv_verbose = false # --verbose: every file each step writes, as rusp new and rusp build print them
  $cv_to_minitest = false # --to-minitest: RSpec specs as Minitest tests (cli/convert_rspec.rb)

  # One step of the conversion: its lines muted (unless --verbose), a
  # spinner with LABEL while it runs, then one line: VERB, what the block
  # answers, and how long it took.
  # A long step (the gems' Spinel probes, the build) says what it is doing
  # when it starts, where there is no spinner (output to a file or a pipe).
  #: (String, String, ?bool) { () -> String } -> void
  def self.convert_step(verb, label, long = false)
    t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    say "#{verb.rjust(12)}  #{label} ..." if long && !$cv_verbose && (!$stdout.tty? || $rusp_spinner_off)
    $rusp_say_mute = !$cv_verbose
    text = ""
    begin
      text = $cv_verbose ? yield : with_spinner(label) { yield }
    ensure
      $rusp_say_mute = false
    end
    status(verb, "#{text}  #{dim(duration_text(Process.clock_gettime(Process::CLOCK_MONOTONIC) - t))}")
  end

  # The Gemfile in one line: what was kept, replaced, removed, dropped.
  #: () -> String
  def self.convert_gemfile_line
    parts = ["#{$cv_gem_kept.size} kept"]
    parts << "#{$cv_gem_compat.size} as Rusp-compatible gems" unless $cv_gem_compat.empty?
    parts << "#{$cv_gem_replaced.size} database driver#{$cv_gem_replaced.size == 1 ? "" : "s"} as Rusp's adapter" unless $cv_gem_replaced.empty?
    parts << "#{$cv_gem_removed.size} removed (built in)"
    parts << "#{$cv_gem_builtin.size} dropped for Rusp's built-in tools" unless $cv_gem_builtin.empty?
    parts << "#{$cv_gem_dropped.size} dropped (no Rusp equivalent)"
    parts.join(", ")
  end

  # rusp build's outcome in one line.
  #: () -> String
  def self.convert_build_line
    return "builds" if $cv_built == "yes"
    "#{$cv_check.size} problem#{$cv_check.size == 1 ? "" : "s"} (#{convert_kinds.map { |k| "#{$cv_check.count { |c| c[0] == k }} #{k}" }.join(", ")})"
  end

  # What a dropped admin gem leaves that would stop the app: ActiveAdmin's
  # registrations in app/admin; and rusp new's admin resource for a model
  # the app's Avo resource covers (the app's own wins).
  #: (String, Array[Array[String]]) -> void
  def self.convert_gem_leftovers(dest, gems)
    # controllers an admin gem generated (class Avo::PostsController <
    # Avo::ResourcesController): Rusp's admin panel serves those pages
    Dir.glob(File.join(dest, "app/controllers/**/*_controller.rb")).sort.each do |f|
      m = File.read(f).match(/^\s*class\s+[\w:]+\s*<\s*(?:::)?(Avo|ActiveAdmin|Administrate|RailsAdmin|MissionControl)::\w+/)
      next if m.nil?
      rel = f.delete_prefix(dest + "/")
      File.delete(f)
      $cv_copied.delete(rel)
      $cv_rewritten.reject! { |r| r[0] == rel }
      $cv_left << [rel, "a controller of the #{m[1]} gem's: Rusp's admin panel takes its place"]
    end
    Dir.glob(File.join(dest, "app/admin/**/*.rb")).sort.each do |f|
      rel = f.delete_prefix(dest + "/")
      if File.read(f).match?(/^\s*ActiveAdmin\.register\b/)
        File.delete(f)
        $cv_copied.delete(rel)
        $cv_left << [rel, "an ActiveAdmin page: Rusp's admin panel shows every model (app/admin/*_admin.rb customizes one, docs/admin.md)"]
        next
      end
      next if File.exist?(File.join($cv_src, rel)) # (the app's own)
      m = File.read(f)[/^\s*class\s+(\w+)Admin\s*</, 1].to_s
      next if m.empty?
      avo = Dir.glob(File.join($cv_src, "app/avo/resources/**/*.rb")).any? do |a|
        t = File.read(a)
        t.match?(/^\s*class\s+(?:::)?Avo::Resources::#{m}\s*</) || t.match?(/^\s*self\.model_class\s*=\s*:*"?#{m}"?\s*$/)
      end
      File.delete(f) if avo
    end
  end

  # rusp new gave the app authentication (its concern, and the admin's login
  # over it); the app's own ApplicationController, copied over rusp new's,
  # includes it too, unless the app signs users in its own way.
  #: (String) -> void
  def self.convert_keep_authentication(dest)
    return if $rusp_new_skip_tools.include?("auth") # (the app's own users: convert_own_users?)
    ctrl = File.join(dest, "app/controllers/application_controller.rb")
    return unless File.exist?(ctrl) && File.exist?(File.join(dest, "app/controllers/concerns/authentication.rb"))
    src = File.read(ctrl)
    return if src.include?("include Authentication") || src.match?(/\bdef current_user\b|\bauthenticate_user!|\bdevise\b/i)
    out = src.sub(/(class ApplicationController < [\w:]+\n)/) { |m| m + "  include Authentication\n" }
    return if out == src
    File.write(ctrl, out)
    status("update", "app/controllers/application_controller.rb (include Authentication: the admin's login signs in through it)")
  end

  # DEST as `rusp new` writes it. A DEST that already has files (--force)
  # gets the new app's files written over its own.
  #: (String) -> void
  def self.convert_fresh_app(dest)
    name = File.basename(dest)
    $rusp_new_summary_quiet = true # (convert_summary says what to run next)
    # An app with its own users keeps its own sign-in: rusp new's (its users
    # and sessions migrations, controllers, views and the admin's login over
    # them) would be a second one, over the app's users table.
    # A Devise app gets Rusp's authentication in Devise's place
    # (cli/convert_devise.rb); any other app keeps what it has: its own
    # sign-in, or none (no second users table, sign-in pages or their tests).
    $cv_devise = convert_devise_app?($cv_src)
    $rusp_new_skip_tools << "auth" unless $cv_devise
    # (Devise's place: authentication as the app's own code, which cli/convert_devise.rb rewrites)
    $rusp_new_auth_owned = $cv_devise
    if Dir.exist?(dest) && !Dir.children(dest).empty?
      tmp = File.join(File.dirname(dest), ".rusp-convert-#{Time.now.to_i}")
      mkdir_p(tmp)
      Dir.chdir(tmp)
      new_app(name)
      convert_copy_tree(File.join(tmp, name), dest, "")
      Dir.chdir(File.dirname(dest))
      convert_rm_rf(tmp)
    else
      Dir.rmdir(dest) if Dir.exist?(dest)
      mkdir_p(File.dirname(dest))
      Dir.chdir(File.dirname(dest))
      new_app(name)
    end
  end

  # Does the app sign users in itself (a User model, a users table of its
  # migrations, or an Authentication concern)?
  #: (String) -> bool
  def self.convert_own_users?(src)
    File.exist?(File.join(src, "app/models/user.rb")) || File.exist?(File.join(src, "app/controllers/concerns/authentication.rb")) ||
      !Dir.glob(File.join(src, "db/migrate/*_create_users.rb")).empty?
  end

  #: (String, String, String) -> void
  def self.convert_copy_tree(from, to, rel)
    dir = rel.empty? ? from : File.join(from, rel)
    Dir.children(dir).sort.each do |c|
      r = rel.empty? ? c : File.join(rel, c)
      if File.directory?(File.join(from, r))
        mkdir_p(File.join(to, r))
        convert_copy_tree(from, to, r)
      else
        convert_copy_bytes(File.join(from, r), File.join(to, r))
      end
    end
  end

  #: (String) -> void
  def self.convert_rm_rf(path)
    if File.directory?(path)
      Dir.children(path).each { |c| convert_rm_rf(File.join(path, c)) }
      Dir.rmdir(path)
    elsif File.exist?(path)
      File.delete(path)
    end
  end

  #: (String, String) -> void
  def self.convert_copy_bytes(from, to)
    mkdir_p(File.dirname(to))
    File.delete(to) if File.exist?(to)
    File.binwrite(to, File.binread(from))
    File.chmod(0o755, to) if convert_script_file?(from)
  end

  # A script (bin/, script/, or a file starting with #!): executable in DEST too.
  #: (String) -> bool
  def self.convert_script_file?(path)
    return true if path.include?("/bin/") || path.include?("/script/")
    head = File.binread(path)[0, 2].to_s
    head == "#!"
  end

  # The files of SRC, relative, in order; directories of CONVERT_SKIP_DIRS
  # (and vendor/, but its javascript) are noted, not walked.
  #: (String, String, Array[String]) -> void
  def self.convert_walk(src, rel, out)
    dir = rel.empty? ? src : File.join(src, rel)
    Dir.children(dir).sort.each do |c|
      r = rel.empty? ? c : File.join(rel, c)
      path = File.join(src, r)
      if File.directory?(path)
        reason = CONVERT_SKIP_DIRS[r].to_s
        reason = "" if r == "spec" && !$cv_to_minitest # (rusp test runs the specs as they are: cli/rspec.rb)
        reason = "" if r == "app/views/pwa" && convert_pwa_routed? # (served: Rusp's offline layer reads these files)
        if reason.empty? && convert_vite_output_dirs.include?(r)
          reason = "files the old stack's Vite gem built: `rusp build` builds the frontend and embeds it under /vite/"
        end
        if reason.empty? && r.start_with?("vendor/") && r != "vendor/javascript" && !r.start_with?("vendor/javascript/")
          reason = r == "vendor/bundle" || r == "vendor/cache" ? "installed gems (Bundler): Rusp compiles the gems the Gemfile keeps" : "vendored files Rusp does not read"
        end
        if reason.empty? && rel.empty? && !CONVERT_TOP_DIRS.include?(c) && convert_app_folder_globs.any? { |g| g == c || g.start_with?(c + "/") }
          # folders of app code (Rusp.app_folders, packs/*/app): taken whole
          convert_walk(src, r, out)
          next
        end
        if reason.empty? && rel.empty? && !CONVERT_TOP_DIRS.include?(c) && convert_code_names_dir?(c)
          # a folder of files the app's code or tests read (Rails.root.join("courses/...")): copied as it is
          $cv_data_dirs << c
          convert_walk(src, r, out)
          next
        end
        if reason.empty? && rel.empty? && !CONVERT_TOP_DIRS.include?(c)
          reason = "not part of the app's code: Rusp does not read it"
          # locale files an initializer loads from here (Rusp.locale_files) come along
          globs = convert_locale_globs.select { |g| g.start_with?(c + "/") }
          unless globs.empty?
            globs.each do |g|
              Dir.glob(File.join(src, g)).sort.each { |f| out << f.delete_prefix(src + "/") unless File.directory?(f) }
            end
            reason = "not part of the app's code: Rusp does not read it (its locale files are kept: Rusp.locale_files)"
          end
        end
        if !reason.empty?
          $cv_left << [r + "/", reason] if convert_has_files?(path)
          # Tailwind's stylesheet comes along: rusp build serves it when no
          # Tailwind CLI is at hand to build it again
          out << "app/assets/builds/tailwind.css" if r == "app/assets/builds" && File.exist?(File.join(path, "tailwind.css"))
          next
        end
        convert_walk(src, r, out)
      else
        out << r
      end
    end
  end

  CONVERT_TOP_DIRS = %w[app bin config db lib public test spec vendor script docs]

  #: (String) -> bool
  def self.convert_has_files?(dir)
    Dir.children(dir).each do |c|
      next if c == ".keep" || c == ".gitkeep" || c == ".DS_Store"
      p = File.join(dir, c)
      return true unless File.directory?(p)
      return true if convert_has_files?(p)
    end
    false
  end

  # Why a file of SRC is left out ("" = it is taken). A reason starting
  # with "rusp:" means DEST keeps the file `rusp new` wrote.
  #: (String) -> String
  def self.convert_skip_reason(rel)
    base = File.basename(rel)
    return "-" if base == ".keep" || base == ".gitkeep" || base == ".DS_Store" || rel == "Gemfile" # the Gemfile: convert_gemfile
    return "" if convert_frontend_file?(rel)
    r = CONVERT_SKIP_FILES[rel].to_s
    return r unless r.empty?
    dest = File.join($cv_dest, rel)
    case rel
    when "Dockerfile"
      return File.exist?(dest) ? "rusp:builds an image for the interpreter and Puma; Rusp's Dockerfile builds the binary" : "builds an image for the interpreter and Puma: a Rusp app deploys as one binary (docs/deploy.md)"
    when ".dockerignore"
      return File.exist?(dest) ? "rusp:goes with the old Dockerfile" : "goes with the old Dockerfile"
    when ".gitignore"
      return File.exist?(dest) ? "rusp:Rusp's lists the binary and the run-time files (tmp/ holds the generated sources) (add the app's own entries back)" : "the old repository's ignore list"
    when "bin/setup", "bin/dev"
      return "rusp:a stock script of the old stack; Rusp's runs bin/rusp" if File.exist?(dest) && convert_stock_script?(rel)
    when "config/credentials.yml.enc"
      # read as it is; the key that goes with it replaces the one `rusp new` made
      unless File.exist?(File.join($cv_src, "config/master.key"))
        own = File.join($cv_dest, "config/master.key")
        File.delete(own) if File.exist?(own)
        convert_human(rel, "credentials whose key is not in config/master.key", "put the key in config/master.key, or in RAILS_MASTER_KEY (or RUSP_MASTER_KEY) where the app runs")
      end
      return ""
    end
    if rel == "config/master.key" && !File.exist?(File.join($cv_src, "config/credentials.yml.enc"))
      # the key of no main file: the one `rusp new` encrypted goes with the key it replaces
      own = File.join($cv_dest, "config/credentials.yml.enc")
      File.delete(own) if File.exist?(own)
    end
    return "" if convert_credentials_file?(rel)
    if rel.start_with?("config/") && !rel.start_with?("config/locales/") && !rel.start_with?("config/environments/") &&
       !rel.start_with?("config/initializers/") && !CONVERT_CONFIG_FILES.include?(rel)
      # a data file the app's code reads (Rails.root.join("config/x.json")) comes along
      return "" if !rel.end_with?(".rb") && convert_code_names?(rel)
      return rel.match?(/\Aconfig\/deploy\.[\w-]+\.yml\z/) ? "Kamal's configuration: a Rusp app deploys as one binary (docs/deploy.md)" :
               rel.match?(/\Aconfig\/puma[\w-]*\.rb\z/) ? "the binary is the server" : "Rusp does not read it"
    end
    if rel.start_with?("config/environments/") && !rel.end_with?(".rb")
      return "Rusp does not read it"
    end
    if rel.match?(%r{(\A|/)db/migrate/\d+_\w+\.active_storage\.rb\z})
      return "an Active Storage migration (active_storage_* tables): Rusp keeps attachments in its own tables, storage_blobs " \
             "and storage_attachments, which it creates itself (has_one_attached and the rest are unchanged; copy storage/ and the rows yourself to keep old uploads)"
    end
    if rel.start_with?("db/") && (rel.end_with?(".sqlite3") || rel.include?(".sqlite3-"))
      return "a database file: run-time data"
    end
    unless rel.include?("/")
      return "" if convert_doc_file?(rel) || rel == "Gemfile"
      return "not part of the app's code: Rusp does not read it"
    end
    ""
  end

  # The encrypted credentials and their keys: Rusp reads them as they are.
  #: (String) -> bool
  def self.convert_credentials_file?(rel)
    rel == "config/master.key" || rel.match?(%r{\Aconfig/credentials/[\w.-]+\.(yml\.enc|key)\z})
  end

  CONVERT_CONFIG_FILES = %w[config/application.rb config/routes.rb config/database.yml config/storage.yml config/cable.yml
                            config/cache.yml config/queue.yml config/importmap.rb config/schedule.rb config/telemetry.rb
                            config/admin.rb config/initializers/telemetry.rb config/initializers/admin.rb config/vite.json]

  # The JavaScript frontend's own files at the top of an app that builds one
  # with Vite (or a package.json build script): kept, `rusp build` and
  # `rusp server` run the frontend from them (cli/frontend.rb).
  #: (String) -> bool
  def self.convert_frontend_file?(rel)
    return false if rel.include?("/")
    return false unless rel.match?(/\A(package\.json|package-lock\.json|yarn\.lock|pnpm-lock\.yaml|pnpm-workspace\.yaml|bun\.lockb?|\.npmrc|\.nvmrc|\.node-version|tsconfig(\.[\w-]+)?\.json|jsconfig\.json|vite\.config\.[cm]?[jt]s|postcss\.config\.[cm]?js|tailwind\.config\.[cm]?[jt]s)\z/)
    convert_src_frontend?
  end

  # Does SRC build a frontend from its root (a package.json with a Vite
  # config or a "build" script)?
  #: () -> bool
  def self.convert_src_frontend?
    pj = File.join($cv_src, "package.json")
    return false unless File.file?(pj)
    return true unless frontend_vite_config($cv_src).empty?
    File.read(pj).match?(/"build"\s*:/)
  end

  # public/ folders the old stack's Vite gem built into (config/vite.json's
  # publicOutputDir of every environment, and its default, vite).
  #: () -> Array[String]
  def self.convert_vite_output_dirs
    return $cv_vite_out if $cv_vite_out_read
    $cv_vite_out_read = true
    out = $cv_vite_out
    path = File.join($cv_src, "config/vite.json")
    return out unless File.file?(path)
    out << "public/vite"
    data = begin
      YAML.load(File.read(path))
    rescue StandardError
      nil
    end
    if data.is_a?(Hash)
      data.each do |_env, h|
        next unless h.is_a?(Hash)
        d = h["publicOutputDir"]
        x = "public/" + d.to_s.delete_prefix("/").delete_suffix("/")
        out << x unless d.nil? || d.is_a?(Hash) || d.to_s.empty? || out.include?(x)
      end
    end
    out
  end

  #: (String) -> bool
  def self.convert_doc_file?(rel)
    rel.match?(/\A(README|CHANGELOG|CONTRIBUTING|SECURITY|CODE_OF_CONDUCT|AUTHORS|LICENSE|COPYING|MIT-LICENSE)(\.\w+)?\z/i) ||
      rel.end_with?(".md")
  end

  # A bin/setup or bin/dev as the old stack's generator writes it (Rusp's own
  # does the same job), rather than one the app wrote itself.
  #: (String) -> bool
  def self.convert_stock_script?(rel)
    src = File.read(File.join($cv_src, rel))
    code = src.lines.map { |l| l.strip }.reject { |l| l.empty? || l.start_with?("#") }
    if rel == "bin/dev"
      return code.all? { |l| l.match?(/\A(exec\s+["'](\.\/)?bin\/rails["'],\s*["']server["'].*|exec\s+(\.\/)?bin\/rails\s+server.*|exec foreman start.*|if !? ?(command|gem) .*|gem install foreman.*|fi|end|export PORT=.*|PORT=.*|\$?\s*)\z/) }
    end
    src.include?("APP_ROOT = File.expand_path(\"..\", __dir__)") && src.include?("bin/rails db:prepare") && !src.include?("gum ")
  end

  # ---- one file -----------------------------------------------------------------

  #: (String) -> void
  def self.convert_file(rel)
    reason = convert_skip_reason(rel)
    return if reason == "-"
    if reason.start_with?("rusp:")
      $cv_rusp << [rel, reason.delete_prefix("rusp:")]
      return
    end
    unless reason.empty?
      $cv_left << [rel, reason]
      return
    end
    from = File.join($cv_src, rel)
    to = File.join($cv_dest, rel)
    # (spec/ as it was: rusp test runs it with RSpec, cli/rspec.rb; a folder the code reads, as it was)
    unless convert_text_path?(rel) && !rel.start_with?("spec/") && !$cv_data_dirs.include?(rel.split("/").first.to_s)
      convert_copy_bytes(from, to)
      $cv_copied << rel
      convert_key_file(rel, to) if rel.end_with?(".key") && convert_credentials_file?(rel)
      return
    end
    src = File.read(from)
    $cv_notes = [""].first(0)
    $cv_skip = ""
    out = convert_transform(rel, src)
    unless $cv_skip.empty?
      $cv_left << [rel, $cv_skip]
      return
    end
    mkdir_p(File.dirname(to))
    File.delete(to) if File.exist?(to)
    File.write(to, out)
    File.chmod(0o755, to) if convert_script_file?(from)
    if out == src || $cv_notes.empty?
      $cv_copied << rel
    else
      $cv_rewritten << [rel, $cv_notes.uniq.join("; ")]
    end
  end

  # A credentials key: readable by its owner only, and never committed.
  #: (String, String) -> void
  def self.convert_key_file(rel, to)
    File.chmod(0o600, to)
    gi = File.join($cv_dest, ".gitignore")
    return unless File.exist?(gi)
    text = File.read(gi)
    pattern = "/#{File.dirname(rel)}/*.key"
    return if text.include?("/" + rel) || text.include?(pattern)
    File.write(gi, text + (text.end_with?("\n") ? "" : "\n") + pattern + "\n")
  end

  # Files a transform may change (the rest are copied byte for byte).
  #: (String) -> bool
  def self.convert_text_path?(rel)
    return true if rel.end_with?(".rb") || rel.end_with?(".rake") || rel.end_with?(".md") || rel == "config/database.yml"
    return true if rel.start_with?("bin/") || (rel.start_with?("script/") && File.extname(rel).empty?)
    # (templates: Pagy's and ViewComponent's calls in them, convert_transform)
    return true if rel.start_with?("app/") && rel.end_with?(".erb")
    false
  end

  #: (String, String) -> String
  def self.convert_transform(rel, src)
    return convert_application_rb(src, rel) if rel == "config/application.rb"
    return convert_environment_rb(src, rel) if rel.start_with?("config/environments/")
    return convert_initializer(src, rel) if rel.start_with?("config/initializers/")
    return convert_database_yml(src, rel) if rel == "config/database.yml"
    return convert_importmap(src, rel) if rel == "config/importmap.rb"
    return convert_test_helper(src, rel) if rel == "test/test_helper.rb"
    return convert_commands(src, rel) if rel.end_with?(".md")
    out = src
    if rel == "config/routes.rb"
      out = convert_routes(out, rel)
    end
    out = convert_requires(out, rel) if rel.end_with?(".rb") || rel.end_with?(".rake") || rel.start_with?("bin/") || rel.start_with?("script/")
    # (Pagy left the Gemfile: its calls as Rusp's pagination, cli/convert_pagy.rb)
    out = convert_pagy(out, rel) if $cv_gone_gems.include?("pagy") && rel.start_with?("app/") && (rel.end_with?(".rb") || rel.end_with?(".erb"))
    # (ViewComponent left the Gemfile: its components as Rusp's, cli/convert_components.rb)
    if $cv_gone_gems.include?("view_component") && rel.start_with?("app/") && (rel.end_with?(".rb") || rel.end_with?(".erb"))
      out = convert_view_component(out, rel)
    end
    if rel.start_with?("bin/") || rel.start_with?("script/")
      out = convert_commands(out, rel)
      convert_script_notes(out, rel)
    end
    out
  end

  # ---- rewrites -----------------------------------------------------------------

  # Require lines of the framework, the bundle and the boot files: Rusp's
  # build loads all of that itself.
  #: (String, String) -> String
  def self.convert_requires(src, rel)
    out = +""
    n = 0
    gone = [""].first(0)
    src.each_line do |line|
      if convert_framework_require?(line)
        n += 1
        next
      end
      g = convert_gone_require(line)
      unless g.empty?
        # (a gem that left the Gemfile, or one the old bundle brought along
        # that Rusp does not compile: its calls are listed for a human)
        out << line.sub(/\A(\s*)/) { "#{$1}# rusp: the #{g} gem is not in the Rusp app (CONVERSION.md)  " }
        gone << g unless gone.include?(g)
        unless $cv_gone_gems.include?(g)
          convert_human("#{rel}:#{src.lines.index(line).to_i + 1}", line.strip, "requires #{g}, which came with the old bundle: #{convert_gem_fix(g)}")
          ($cv_gem_uses[g] ||= [""].first(0)) << "#{rel}:#{src.lines.index(line).to_i + 1}"
        end
        next
      end
      out << line
    end
    $cv_notes << "#{n} framework require line#{n == 1 ? "" : "s"} removed" if n > 0
    $cv_notes << "the require of #{gone.join(", ")} commented out (the gem left the Gemfile)" unless gone.empty?
    out
  end

  # The gem that left the Gemfile a `require "name"` / `require "name/part"`
  # line loads, or "".
  #: (String) -> String
  def self.convert_gone_require(line)
    m = line.match(/\A\s*require\s*\(?\s*["']([\w.\/-]+)["']\s*\)?\s*\z/)
    return "" if m.nil?
    feature = m[1].to_s
    top = feature.split("/").first.to_s
    ($cv_gone_gems + convert_bundle_only_gems).each do |g|
      return g if feature == g || top == g || feature == g.tr("-", "/") || feature.start_with?(g.tr("-", "/") + "/") || top == g.tr("-", "_")
    end
    ""
  end

  # Ruby's default and bundled gems: required as they are (Spinel's library).
  CONVERT_STDLIB_GEMS = %w[uri logger base64 bigdecimal date erb psych prettyprint pp drb tsort rexml benchmark matrix securerandom
                           digest open3 fileutils tempfile set forwardable delegate singleton observer ostruct openssl zlib csv yaml reline
                           irb rdoc racc strscan stringio io-console etc pathname time timeout net-http net-smtp net-pop net-imap
                           net-protocol mutex_m getoptlong abbrev resolv ipaddr english monitor find shellwords optparse cgi weakref
                           pstore syslog nkf bundler rake minitest test-unit power_assert prime rbs debug fiddle readline io-wait
                           io-nonblock ruby2_keywords error_highlight did_you_mean syntax_suggest json]

  $cv_bundle_only = [""].first(0)
  $cv_bundle_only_read = false

  # Gems of the old Gemfile.lock the Rusp app does not have and Rusp knows
  # it does not compile (a C extension, or one Rusp has a tool in place
  # of): nokogiri, which came with Rails, when the app requires it itself.
  #: () -> Array[String]
  def self.convert_bundle_only_gems
    return $cv_bundle_only if $cv_bundle_only_read
    $cv_bundle_only_read = true
    lock = File.join($cv_src, "Gemfile.lock")
    kept = $cv_gem_kept.map { |k| k[0].to_s }
    unless File.exist?(lock)
      # (no lockfile: the gems Rusp knows it does not compile, when the Gemfile does not keep them)
      (GEMS_KNOWN_CEXT + GEM_ALTERNATIVES.keys).each do |n|
        $cv_bundle_only << n unless kept.include?(n) || CONVERT_GEMS_REMOVED.key?(n) || CONVERT_STDLIB_GEMS.include?(n) || $cv_bundle_only.include?(n)
      end
      return $cv_bundle_only
    end
    # the lockfile's tree: gem -> the gems it depends on
    deps = { "" => [""] }
    deps.delete("")
    cur = ""
    File.read(lock).each_line do |l|
      if (m = l.match(/\A    ([A-Za-z0-9_.-]+) \(/))
        cur = m[1].to_s
        deps[cur] ||= [""].first(0)
      elsif (m = l.match(/\A      ([A-Za-z0-9_.-]+)(?: \(|\s*\z)/)) && !cur.empty?
        deps[cur] << m[1].to_s
      elsif !l.start_with?("    ")
        cur = ""
      end
    end
    closure = lambda do |seeds|
      seen = [""].first(0)
      todo = seeds.dup
      until todo.empty?
        g = todo.shift.to_s
        next if seen.include?(g)
        seen << g
        (deps[g] || [""].first(0)).each { |d| todo << d }
      end
      seen
    end
    needed = closure.call(kept)
    # what the dropped gems brought along (async-http under async-websocket),
    # less what a kept gem needs too
    brought = closure.call($cv_gone_gems) - $cv_gone_gems - needed
    deps.each_key do |n|
      next if kept.include?(n) || $cv_bundle_only.include?(n) || CONVERT_GEMS_REMOVED.key?(n) || gems_spinel_provided?(n) || CONVERT_STDLIB_GEMS.include?(n)
      # (only gems Rusp knows it does not compile, or ones only a dropped
      # gem needed: a standard library gem in the lockfile, uri or logger,
      # is still required as it is)
      next unless GEM_ALTERNATIVES.key?(n) || CONVERT_GEMS_PORTED.key?(n) || GEMS_KNOWN_CEXT.include?(n) || brought.include?(n)
      $cv_bundle_only << n
    end
    $cv_bundle_only
  end

  #: (String) -> bool
  def self.convert_framework_require?(line)
    return true if line.match?(/\A\s*require\s*\(?\s*["'](rails|rails\/[\w\/]+|active_\w+(\/[\w\/]+)?|action_\w+(\/[\w\/]+)?|bundler\/setup|bootsnap\/setup|sprockets\/railtie|propshaft|importmap-rails|turbo-rails|stimulus-rails|bcrypt|sqlite3|pg|mysql2|puma)["']\s*\)?\s*\z/)
    return true if line.match?(/\A\s*require_relative\s*\(?\s*["'](\.\.\/)*(config\/)?(boot|environment)["']\s*\)?\s*\z/)
    return true if line.match?(/\A\s*Bundler\.require\b/)
    false
  end

  # config/application.rb: the Application class inherits Rusp::Application;
  # settings Rusp has stay, the others are removed (and listed).
  #: (String, String) -> String
  def self.convert_application_rb(src, rel)
    out = convert_settings(src, rel)
    o2 = out.sub(/<\s*Rails::Application\b/, "< Rusp::Application")
    $cv_notes << "Rails::Application -> Rusp::Application" if o2 != out
    o2
  end

  # The code folders the old app adds (config.paths, autoload_paths and
  # eager_load_paths in its config/application.rb, as rusp build reads
  # them: rails_path_config) and packs/*/app: their top folders are copied
  # whole.
  #: () -> Array[String]
  def self.convert_app_folder_globs
    return $cv_app_globs if $cv_app_globs_read
    $cv_app_globs_read = true
    rails_path_config($cv_src).each { |p| $cv_app_globs << p[1].to_s unless p[0] == "lib" || $cv_app_globs.include?(p[1].to_s) }
    $cv_app_globs << "packs/*/app" unless $cv_app_globs.include?("packs/*/app") || Dir.glob(File.join($cv_src, "packs/*/app")).empty?
    $cv_app_globs
  end

  # An environment file in Rusp's form, with Rusp's defaults for the
  # settings the app's file does not make (from the file `rusp new` wrote).
  #: (String, String) -> String
  def self.convert_environment_rb(src, rel)
    out = convert_settings(src, rel)
    fresh = File.join($cv_dest, rel)
    return out unless File.exist?(fresh)
    have = [""].first(0)
    out.each_line do |l|
      k = config_setting(l)
      have << k unless k.empty? || l.lstrip.start_with?("#")
    end
    add = +""
    File.read(fresh).each_line do |l|
      next if l.lstrip.start_with?("#")
      k = config_setting(l)
      next if k.empty? || have.include?(k)
      add << l
      have << k
    end
    return out if add.empty?
    lines = out.lines
    i = lines.size - 1
    i -= 1 while i >= 0 && lines[i].to_s.strip != "end"
    return out if i < 0
    $cv_notes << "Rusp's defaults added for #{add.lines.map { |l| config_setting(l) }.join(", ")}"
    (lines[0, i].to_a.join + "\n  # Rusp's defaults for this environment (rusp new):\n" + add + lines[i..].to_a.join).gsub(/\n\n\n+/, "\n\n")
  end

  # The settings rewrite shared by config/application.rb, the environments
  # and the initializers: framework require lines go, `Rails.application.configure do`
  # becomes `Rusp.configure do |config|`, a setting Rusp has no knob for is
  # removed with the comment lines right above it (and listed).
  #: (String, String) -> String
  def self.convert_settings(src, rel)
    out = [""].first(0)
    lines = src.lines
    removed_req = 0
    dropped = 0
    i = 0
    while i < lines.size
      line = lines[i].to_s
      if convert_framework_require?(line)
        removed_req += 1
        convert_pop_comments(out)
        i += 1
        next
      end
      if line.match?(/\A\s*if\s+Rails\.root\.join\(["']tmp\/caching-dev\.txt["']\)\.exist\?/)
        # the toggle of a development-cache command Rusp does not have
        ind = line[/\A\s*/].to_s
        j = i + 1
        j += 1 while j < lines.size && lines[j].to_s.rstrip != ind + "end"
        $cv_settings << ["#{rel}:#{i + 1}", "the dev:cache toggle (tmp/caching-dev.txt)"]
        dropped += 1
        convert_pop_comments(out)
        i = j + 1
        next
      end
      if line.match?(/\A\s*Rails\.application\.configure\s+do\s*\z/)
        out << line.sub("Rails.application.configure do", "Rusp.configure do |config|")
        $cv_notes << "Rails.application.configure -> Rusp.configure"
        i += 1
        next
      end
      fe = config_foreign_block_end(lines, i)
      if fe >= 0
        # another library's configure block: its settings are its own
        (i..fe).each { |k| out << lines[k].to_s }
        i = fe + 1
        next
      end
      key = config_setting(line)
      if key.empty? || line.lstrip.start_with?("#") || (rel.start_with?("config/initializers/") && (key == "to_prepare" || key == "after_initialize")) ||
         PATH_SETTING_KEYS.include?(key.split(".").first.to_s) || key.split(".").first.to_s == "middleware"
        # (code paths and Rack middleware stay as written: rusp build reads them, rails_path_config, cli/rack.rb)
        # (an initializer's to_prepare / after_initialize block stays: rusp build runs it once the app has loaded)
        out << line
        i += 1
        next
      end
      j = config_statement_end(lines, i)
      stmt = +""
      (i..j).each { |k| stmt << lines[k].to_s }
      if key == "action_mailer.delivery_method" && stmt.match?(/=\s*:letter_opener(_web)?\b/)
        # letter_opener's page: Rusp's dev mailbox (/mail) is that
        out << stmt.sub(/:letter_opener(_web)?\b/, ":inbox")
        $cv_notes << "delivery_method :letter_opener -> :inbox (Rusp's dev mailbox, /mail)"
      elsif CONFIG_SETTINGS.include?(key) || custom_setting?(key)
        # (config.x: the app's own settings, kept: lib/rusp/support/custom_settings.rb)
        out << config_durations(stmt)
      else
        full = line[/config\.([\w.]+)/, 1].to_s
        $cv_settings << ["#{rel}:#{i + 1}", "config.#{full.empty? ? key : full}"]
        dropped += 1
        convert_pop_comments(out)
      end
      i = j + 1
    end
    $cv_notes << "#{removed_req} framework require line#{removed_req == 1 ? "" : "s"} removed" if removed_req > 0
    $cv_notes << "#{dropped} setting#{dropped == 1 ? "" : "s"} Rusp does not use removed" if dropped > 0
    convert_tidy(out.join)
  end

  # The comment lines right above a line that was removed (they described it).
  #: (Array[String]) -> void
  def self.convert_pop_comments(out)
    out.pop while !out.empty? && out.last.to_s.lstrip.start_with?("#") && !out.last.to_s.include?("frozen_string_literal")
  end

  # Blank lines squeezed, none just inside a block.
  #: (String) -> String
  def self.convert_tidy(s)
    lines = s.gsub(/\n[ \t]*\n([ \t]*\n)+/, "\n\n").lines
    out = [""].first(0)
    lines.each_with_index do |l, k|
      if l.strip.empty?
        prev = out.last.to_s
        nxt = lines[k + 1].to_s
        next if prev.match?(/\b(do|do \|\w+\|)\s*\z/) || prev.match?(/\A\s*(class|module)\s/) || nxt.strip == "end" || out.empty?
      end
      out << l
    end
    out.join.sub(/\n+\z/, "\n")
  end

  # An initializer: kept with its settings rewritten, or left out when it
  # configures what Rusp does not have (named in the report).
  #: (String, String) -> String
  def self.convert_initializer(src, rel)
    base = File.basename(rel)
    code = convert_code_lines(src)
    known = CONVERT_SKIP_INITIALIZERS[base].to_s
    if base == "content_security_policy.rb"
      out = convert_csp(src)
      return out if $cv_skip.empty? && !out.empty?
      $cv_skip = ""
    end
    if !known.empty?
      unless code.empty?
        first = code[0]
        convert_human("#{rel}:#{first[0]}", first[1].strip[0, 90].to_s, known) if base == "content_security_policy.rb" || base == "cors.rb" || base == "session_store.rb"
      end
      $cv_skip = code.empty? ? "only comments" : known
      return src
    end
    if code.empty?
      $cv_skip = "only comments"
      return src
    end
    src = convert_i18n_lines(src)
    code = convert_code_lines(src)
    # a hook or a class Rusp does not have
    CONVERT_HOOKS.each do |h|
      hit = code.find { |c| c[1].include?(h[0].to_s) }
      next if hit.nil?
      convert_human("#{rel}:#{hit[0]}", hit[1].strip[0, 90].to_s, "left out: #{h[1]}")
      $cv_skip = "uses #{h[0].to_s.delete_suffix("::").delete_suffix("[")}: #{h[1]}"
      return src
    end
    # configures a gem the Gemfile no longer compiles in
    $cv_gone_gems.each do |g|
      toks = convert_gem_constants(g)
      hit = code.find { |c| convert_token_hit?(gen_strip_comment(c[1].to_s), toks) }
      next if hit.nil?
      convert_human("#{rel}:#{hit[0]}", hit[1].strip[0, 90].to_s, "left out: it configures the #{g} gem, which the Gemfile no longer has")
      ($cv_gem_uses[g] ||= [""].first(0)) << "#{rel} (left out)"
      $cv_skip = "configures the #{g} gem (see the Gemfile section)"
      return src
    end
    out = convert_settings(src, rel)
    rest = convert_code_lines(out).reject { |c| c[1].match?(/\A\s*(Rusp\.configure do \|config\||end)\s*\z/) }
    if rest.empty?
      $cv_skip = "only settings Rusp does not use"
      return src
    end
    out
  end

  # config/initializers/content_security_policy.rb: the policy block as
  # Rusp's (its directives are the same methods), the nonce directives as
  # :nonce sources (Rusp makes a random nonce per response), report-only
  # as report_only: true. "" when the file holds anything else.
  #: (String) -> String
  def self.convert_csp(src)
    lines = src.lines
    nonce = [""].first(0)
    report_only = false
    lines.each do |l|
      c = gen_strip_comment(l.chomp).strip
      if (m = c.match(/\Aconfig\.content_security_policy_nonce_directives\s*=\s*(.*)\z/))
        m[1].to_s.scan(/[a-z]+-src(?:-elem)?/).each { |d| nonce << d.tr("-", "_") }
      elsif c.match?(/\Aconfig\.content_security_policy_report_only\s*=\s*true\z/)
        report_only = true
      end
    end
    out = +""
    wrapped = false
    in_policy = false
    pind = ""
    done = false
    lines.each do |l|
      c = gen_strip_comment(l.chomp).strip
      if !in_policy && c.match?(/\ARails\.application\.configure\s+do\z/)
        wrapped = true
        next
      end
      if !in_policy && (m = l.match(/\A(\s*)config\.content_security_policy\s+do\s*\|(\w+)\|\s*\z/))
        in_policy = true
        pind = m[1].to_s
        out << "Rusp.content_security_policy#{report_only ? "(report_only: true)" : ""} do |#{m[2]}|\n"
        next
      end
      if in_policy
        if l.rstrip == pind + "end"
          out << "end\n"
          in_policy = false
          done = true
          next
        end
        line = l.start_with?(pind) ? l[pind.length..].to_s : l
        if (m = line.match(/\A(\s*\w+\.)(\w+)(\s+)(.*?)\s*\z/)) && nonce.include?(m[2].to_s) && !m[4].to_s.include?(":nonce")
          line = "#{m[1]}#{m[2]}#{m[3]}#{m[4]}, :nonce\n"
        end
        out << line
        next
      end
      next if c.empty? && out.empty?
      next if c.start_with?("#") && !done
      next if c.match?(/\Aconfig\.content_security_policy_(nonce_generator|nonce_directives|report_only)\b/) || c.match?(/\A->|\A\}/)
      next if wrapped && c == "end"
      if !c.empty? && !c.start_with?("#")
        $cv_skip = "x"
        return ""
      end
    end
    return "" unless done
    $cv_notes << "the policy block as Rusp.content_security_policy#{nonce.empty? ? "" : " (nonce for #{nonce.map { |n| n.tr("_", "-") }.join(", ")})"}"
    out
  end

  # The locale globs the app's initializers add to the i18n load path.
  #: () -> Array[String]
  def self.convert_locale_globs
    return $cv_locale_globs if $cv_locale_globs_read
    $cv_locale_globs_read = true
    Dir.glob(File.join($cv_src, "config/initializers/*.rb")).sort.each do |f|
      File.read(f).each_line do |l|
        next unless l.match?(/\A\s*(?:Rails\.application\.)?config\.i18n\.load_path\s*(?:\+=|<<|=)/)
        l.scan(/["']([^"']+\.ya?ml)["']/).each { |x| $cv_locale_globs << x[0].to_s }
      end
    end
    $cv_locale_globs
  end

  # The i18n settings of an initializer as Rusp's: the default and
  # available locales as I18n's writers, extra locale files (a load_path
  # of Dir globs) as Rusp.locale_files, which the build expands.
  #: (String) -> String
  def self.convert_i18n_lines(src)
    out = +""
    src.each_line do |line|
      if (m = line.match(/\A(\s*)(?:Rails\.application\.|Rusp::Application\.)?config\.i18n\.(default_locale|available_locales)\s*=\s*(.*?)\s*\z/))
        out << "#{m[1]}I18n.#{m[2]} = #{m[3]}\n"
        $cv_notes << "config.i18n.#{m[2]} -> I18n.#{m[2]}"
        next
      end
      if (m = line.match(/\A(\s*)(?:Rails\.application\.|Rusp::Application\.)?config\.i18n\.load_path\s*(?:\+=|<<|=)\s*(.*?)\s*\z/))
        globs = m[2].to_s.scan(/["']([^"']+\.ya?ml)["']/).map { |x| x[0].to_s }
        if !globs.empty? && !m[2].to_s.match?(/#\{/)
          out << "#{m[1]}Rusp.locale_files #{globs.map { |g| g.dump }.join(", ")}\n"
          $cv_notes << "config.i18n.load_path -> Rusp.locale_files (expanded by rusp build)"
          next
        end
      end
      out << line
    end
    out
  end

  # [line number, line] of each line that is code (not blank, not a comment).
  #: (String) -> Array[Array[String]]
  def self.convert_code_lines(src)
    res = [["", ""]].first(0)
    n = 0
    src.each_line do |l|
      n += 1
      s = l.strip
      next if s.empty? || s.start_with?("#")
      res << [n.to_s, l.chomp]
    end
    res
  end

  # config/routes.rb: the routes of the old stack's built-in controllers.
  #: (String, String) -> String
  def self.convert_routes(src, rel)
    out = +""
    n = 0
    cable = rel == "config/routes.rb" && convert_cable_used? && !src.match?(/^\s*(cable|mount\s+ActionCable)\b/)
    src.each_line do |line|
      n += 1
      code = gen_strip_comment(line.chomp)
      if cable && code.match?(/\A\s*(Rails\.application\.routes\.draw|Rusp\.routes)\s+do\s*(\|\w*\|)?\s*\z/)
        # the cable endpoint is /cable; Rusp's routes say so
        out << line << "  cable \"/cable\" # rusp: Action Cable's endpoint, which Rails mounts by itself\n"
        $cv_notes << "cable \"/cable\" added (Action Cable's endpoint)"
        cable = false
        next
      end
      if code.match?(/["']rails\/health#show["']/)
        # Rusp's health check at the same path, under the route's own name
        # (tests call rails_health_check_path)
        out << line.sub("rails/health#show", "rusp/health#show")
        $cv_notes << "the rails/health route points at Rusp's health check"
        next
      end
      if (tool = convert_engine_mount(code)) && tool.start_with?("mount Rusp::Admin") && out.lines.last.to_s.match?(/\A\s*authenticate\b.*\bdo\s*(\|\w*\|)?\s*\z/)
        # the admin panel checks its own sign-in (app/controllers/admin/application_controller.rb):
        # out of the authenticate block, which is left empty
        opener = out.lines.last.to_s
        out = out.lines[0...-1].join
        out << opener[/\A\s*/].to_s << tool << " # rusp: it was `#{code.strip}`, inside `#{opener.strip}` (the admin panel checks its own sign-in)\n"
        out << opener
        $cv_notes << "`#{code.strip}` mounts Rusp's admin panel, outside the authenticate block"
        next
      end
      if (tool = convert_engine_mount(code))
        # an engine of a gem Rusp has the tool of: the tool, at the same path
        out << line[/\A\s*/].to_s << tool << " # rusp: it was `#{code.strip}`\n"
        $cv_notes << "`#{code.strip}` mounts Rusp's built-in tool"
        next
      end
      if code.match?(/["']rails\/(info|welcome|mailers|conductor)[#\/]/) || code.match?(/\bmount\s+[A-Z]/)
        convert_human("#{rel}:#{n}", code.strip, "a route to an engine or a controller of the old framework: remove it or point it at a controller of the app")
      end
      out << line
    end
    out
  end

  # Engines of gems whose job a Rusp tool does: [engine, the tool, its usual path, a condition].
  CONVERT_ENGINES = [
    ["MissionControl::Jobs::Engine", "Rusp::Jobs", "/jobs", ""], ["Sidekiq::Web", "Rusp::Jobs", "/sidekiq", ""],
    ["GoodJob::Engine", "Rusp::Jobs", "/good_job", ""], ["Avo::Engine", "Rusp::Admin", "/avo", ""],
    ["RailsAdmin::Engine", "Rusp::Admin", "/admin", ""],
    ["LetterOpenerWeb::Engine", "Rusp::Mailbox", "/letter_opener", " if Rusp.env.development?"]
  ]

  # The route line of a tool Rusp has built in, for a line that mounts a
  # gem's engine (mount X::Engine, at: "/x"; mount X => "/x"; mount_avo;
  # ActiveAdmin.routes(self)), or nil.
  #: (String) -> String?
  def self.convert_engine_mount(code)
    c = code.strip
    return "mount Rusp::Admin => \"/admin\"" if c.match?(/\AActiveAdmin\.routes\(\s*self\s*\)\z/)
    if c.match?(/\Amount_avo\b/)
      at = c[/\bat:\s*["']([^"']+)["']/, 1].to_s
      at = convert_avo_root if at.empty?
      return "mount Rusp::Admin => #{(at.empty? ? "/avo" : at).dump}"
    end
    m = c.match(/\Amount\s*\(?\s*([A-Z][\w:]*)\s*(?:=>\s*["']([^"']+)["']|,\s*at:\s*["']([^"']+)["']|,\s*at:|\z|,)/)
    return nil if m.nil?
    e = CONVERT_ENGINES.find { |x| x[0] == m[1].to_s }
    return nil if e.nil?
    at = m[2].to_s.empty? ? m[3].to_s : m[2].to_s
    at = convert_avo_root if at.empty? && e[0] == "Avo::Engine"
    "mount #{e[1]} => #{(at.empty? ? e[2] : at).dump}#{e[3]}"
  end

  # Avo's path (config.root_path in config/initializers/avo.rb), or "".
  #: () -> String
  def self.convert_avo_root
    f = File.join($cv_src, "config/initializers/avo.rb")
    return "" unless File.exist?(f)
    File.read(f).each_line { |l| (m = gen_strip_comment(l).match(/\A\s*config\.root_path\s*=\s*["']([^"']+)["']/)) && (return m[1].to_s) }
    ""
  end

  # config/database.yml: the separate cache, queue and cable databases go
  # (Rusp keeps those tables itself); the rest is read as written.
  # Does the app serve its progressive web app files (a route of its
  # config/routes.rb, not commented out, to the PWA manifest or
  # #service_worker)? Then app/views/pwa comes along: Rusp's PWA controller
  # serves the same routes (docs/offline.md).
  #: () -> bool
  def self.convert_pwa_routed?
    r = File.join($cv_src, "config/routes.rb")
    File.exist?(r) && File.read(r).each_line.any? { |l| gen_strip_comment(l.chomp).match?(/["']rails\/pwa#(manifest|service_worker)["']/) }
  end

  # Does the app use the cable (channels, or Turbo Streams over it), with
  # its endpoint at /cable (its settings give it no other mount path)?
  #: () -> bool
  def self.convert_cable_used?
    return false if Dir.glob(File.join($cv_src, "config/**/*.rb")).any? { |f| File.read(f).match?(/^\s*config\.action_cable\.mount_path\s*=\s*nil/) }
    return true unless Dir.glob(File.join($cv_src, "app/channels/**/*_channel.rb")).reject { |f| File.basename(f) == "channel.rb" }.empty?
    (Dir.glob(File.join($cv_src, "app/views/**/*.erb")) + Dir.glob(File.join($cv_src, "app/models/**/*.rb"))).any? do |f|
      File.read(f).match?(/\bturbo_stream_from\b|\bbroadcasts(_to|_refreshes)?\b|\bbroadcast_\w+_to\b/)
    end
  end

  #: (String, String) -> String
  def self.convert_database_yml(src, rel)
    out = [""].first(0)
    lines = src.lines
    i = 0
    gone = [""].first(0)
    while i < lines.size
      line = lines[i].to_s
      m = line.match(/\A(\s+)([a-z_]+):\s*\z/)
      if m
        ind = m[1].to_s.length
        j = i + 1
        block = [""].first(0)
        while j < lines.size && (lines[j].to_s.strip.empty? || lines[j].to_s.match(/\A\s*/).to_s.length > ind)
          block << lines[j].to_s
          j += 1
        end
        if block.any? { |b| b.match?(/\A\s*migrations_paths:\s*["']?db\/(cache|queue|cable)_migrate/) }
          gone << m[2].to_s
          i = j
          next
        end
      end
      out << line
      i += 1
    end
    $cv_notes << "the #{gone.uniq.join(", ")} database#{gone.uniq.size == 1 ? "" : "s"} of Solid Cache/Queue/Cable removed" unless gone.empty?
    out.join
  end

  # config/importmap.rb: a pin to a file that is neither in app/javascript
  # nor vendor/javascript, nor one Rusp ships (Turbo, Stimulus and its
  # loader: VENDORED_JS), is vendored from the gem that ships it (found in
  # the local install), else commented out.
  #: (String, String) -> String
  def self.convert_importmap(src, rel)
    out = +""
    n = 0
    src.each_line do |line|
      n += 1
      code = gen_strip_comment(line.chomp).strip
      pa = code.match(/\Apin_all_from\s+["']([^"']+)["']/)
      if pa
        dir = File.join($cv_src, pa[1].to_s.delete_suffix("/"))
        if Dir.exist?(dir) && convert_has_files?(dir)
          out << line
        else
          # a folder with no modules pins nothing; Rusp's build wants the folder
          out << "# rusp: #{pa[1]} has no files, so this pins nothing\n# " << line
          $cv_notes << "the pin_all_from of #{pa[1]} (no files) commented out"
        end
        next
      end
      m = code.match(/\Apin\s+["']([^"']+)["'](.*)\z/)
      if m.nil?
        out << line
        next
      end
      name = m[1].to_s
      to = importmap_option(m[2].to_s, "to")
      to = name + ".js" if to.empty?
      if to.start_with?("http://") || to.start_with?("https://") || to.start_with?("/") || VENDORED_JS.include?(File.basename(to)) ||
         File.exist?(File.join($cv_src, "app/javascript", to)) || File.exist?(File.join($cv_src, "vendor/javascript", to))
        out << line
        next
      end
      found = convert_gem_asset(to)
      if !found.empty?
        dest = File.join($cv_dest, "vendor/javascript", to)
        convert_copy_bytes(found, dest)
        $cv_rewritten << ["vendor/javascript/#{to}", "vendored from the #{found.split("/gems/").last.to_s.split("/").first} gem of the local install (pinned by config/importmap.rb)"]
        out << line
      elsif to == "turbo.js" || name == "@hotwired/turbo-rails"
        out << line.sub(/to:\s*["'][^"']+["']/, "to: \"turbo.min.js\"")
        $cv_notes << "#{name} pinned to Rusp's Turbo (turbo.min.js)"
      else
        out << "# rusp: #{to} is in no local gem; put it in vendor/javascript and restore the pin\n# " << line
        $cv_notes << "the pin of #{name} commented out"
        convert_human("#{rel}:#{n}", code, "#{to} is not in app/javascript or vendor/javascript: download it into vendor/javascript/#{to} and restore the line")
      end
    end
    if convert_pwa_routed? && File.exist?(File.join($cv_src, "app/views/pwa/service-worker.js")) && !out.include?("\"rusp-offline\"")
      # the service worker the app serves loads Rusp's offline runtime (docs/offline.md)
      out << "pin \"rusp-offline\", to: \"rusp-offline.js\" # rusp: the runtime its service worker loads (vendored with Rusp)\n"
      $cv_notes << "rusp-offline pinned (the service worker loads it)"
    end
    out
  end

  # A JavaScript file a gem of the local install ships (app/assets/javascripts,
  # vendor/assets/javascripts), "" if none.
  #: (String) -> String
  def self.convert_gem_asset(file)
    gems_rubygems_dirs.each do |d|
      %w[app/assets/javascripts vendor/assets/javascripts app/assets/builds].each do |sub|
        hits = Dir.glob(File.join(d, "gems", "*", sub, file)).sort
        return hits.last.to_s unless hits.empty?
      end
    end
    ""
  end

  # test/test_helper.rb: what loads the environment and the test framework
  # goes (rusp test compiles the tests with the app); the rest stays.
  #: (String, String) -> String
  def self.convert_test_helper(src, rel)
    out = +""
    n = 0
    src.each_line do |line|
      if line.match?(/\A\s*ENV\[["']RAILS_ENV["']\]\s*\|\|=/) || convert_framework_require?(line) ||
         line.match?(/\A\s*require\s+["'](rails\/test_help|minitest\/autorun|minitest\/unit)["']/)
        n += 1
        next
      end
      out << line
    end
    $cv_notes << "#{n} line#{n == 1 ? "" : "s"} loading the environment or the test framework removed" if n > 0
    out.sub(/\A\n+/, "")
  end

  # The old stack's commands (its bin/ script, rake, through bundle exec)
  # as rusp commands; one with no rusp counterpart is left and listed.
  #: (String, String) -> String
  def self.convert_commands(src, rel)
    out = +""
    n = 0
    changed = 0
    src.each_line do |line|
      n += 1
      l = line.gsub(/(["'])((?:\.\/)?bin\/)rails\1(\s*,\s*)(["'])([\w:]+)\4/) do
        q = $1.to_s
        pre = $2.to_s
        sep = $3.to_s
        q2 = $4.to_s
        sub = $5.to_s
        to = CONVERT_COMMANDS[sub].to_s
        if to.empty?
          q + pre + "rails" + q + sep + q2 + sub + q2
        else
          changed += 1
          q + pre + "rusp" + q + sep + q2 + to + q2
        end
      end
      l = l.gsub(/(\A|[\s`"'(;&|])((?:bundle exec )?)((?:\.\/)?bin\/|)(rails|rake) ([\w:]+)/) do
        lead = $1.to_s
        pre = $3.to_s
        tool = $4.to_s
        sub = $5.to_s
        to = CONVERT_COMMANDS[sub].to_s
        to = sub if to.empty? && tool == "rake" && convert_app_task?(sub)
        if to.empty?
          lead + $2.to_s + pre + tool + " " + sub
        else
          changed += 1
          lead + pre + "rusp " + to
        end
      end
      if l.match?(/(\A|[\s`"'(;&|])(\.\/)?(bin\/)?(rails|rake) [\w:]+/) && !rel.end_with?(".md")
        cmd = l[/((\.\/)?(bin\/)?(rails|rake) [\w:]+(\s+[\w:]+)*)/].to_s
        convert_human("#{rel}:#{n}", cmd, "no rusp command does this: remove it, or see `rusp help`")
      end
      out << l
    end
    $cv_notes << "#{changed} command#{changed == 1 ? "" : "s"} now run rusp" if changed > 0
    out
  end

  # Is NAME a task of the app's lib/tasks/*.rake?
  #: (String) -> bool
  def self.convert_app_task?(name)
    leaf = name.split(":").last.to_s
    Dir.glob(File.join($cv_src, "lib/tasks/**/*.rake")).any? { |f| File.read(f).match?(/\btask\s+:?["']?#{leaf}\b/) }
  end

  # A script that loads the app's environment runs as `rusp runner FILE`.
  #: (String, String) -> void
  def self.convert_script_notes(src, rel)
    n = 0
    src.each_line do |l|
      n += 1
      if l.match?(/require(_relative)?\b.*config\/environment/)
        convert_human("#{rel}:#{n}", l.strip, "loads the app's environment: run the script with `rusp runner #{rel}` and remove this line")
      elsif l.match?(/\A\s*(bundle (install|check|config)|require ["']bundler\/inline["'])/)
        convert_human("#{rel}:#{n}", l.strip, "Rusp installs no gems: `rusp gems:check` checks the Gemfile")
      end
    end
  end

  $cv_code_text = ""
  $cv_code_text_read = false

  $cv_data_dirs = [""].first(0) # top-level folders of files the code reads, copied as they are
  $cv_code_and_tests = ""
  $cv_code_and_tests_read = false

  # Does the app's code or its tests (app/, lib/, config/, spec/, test/)
  # name a path in this top-level folder ("courses/ruby/...")?
  #: (String) -> bool
  def self.convert_code_names_dir?(dir)
    unless $cv_code_and_tests_read
      $cv_code_and_tests_read = true
      $cv_code_and_tests = Dir.glob(File.join($cv_src, "{app,lib,config,spec,test}/**/*.{rb,erb,rake}")).map { |f| File.read(f).scrub }.join("\n")
    end
    $cv_code_and_tests.match?(/["'](?:\.\/)?#{Regexp.escape(dir)}\/[\w.-]/)
  end

  # Does the app's code (app/, lib/, config/*.rb) name this file: its path
  # ("config/x.json") or, in quotes, its name?
  #: (String) -> bool
  def self.convert_code_names?(rel)
    unless $cv_code_text_read
      $cv_code_text_read = true
      $cv_code_text = Dir.glob(File.join($cv_src, "{app,lib}/**/*.{rb,erb,rake}")).concat(Dir.glob(File.join($cv_src, "config/**/*.rb")))
                         .map { |f| File.read(f).scrub }.join("\n")
    end
    base = File.basename(rel)
    $cv_code_text.include?(rel) || $cv_code_text.include?("\"#{base}\"") || $cv_code_text.include?("'#{base}'")
  end

  # Where the app uses a dropped gem: "3 places (app/x.rb:4, ...)", or "not called".
  #: (String) -> String
  def self.convert_gem_uses_md(name)
    uses = $cv_gem_uses[name] || [""].first(0)
    return "not called in app/, lib/, config/ or test/" if uses.empty?
    more = uses.size > 3 ? ", ..." : ""
    "#{uses.size} place#{uses.size == 1 ? "" : "s"} (#{uses.first(3).join(", ")}#{more})"
  end

  #: (String, String, String) -> void
  def self.convert_human(where, what, fix)
    $cv_human << [where, what, fix] unless $cv_human.any? { |h| h[0] == where && h[1] == what }
  end

  # .keep files of `rusp new` in folders that now hold the app's files.
  #: (String, String) -> void
  def self.convert_prune_keeps(root, rel)
    dir = rel.empty? ? root : File.join(root, rel)
    kids = Dir.children(dir)
    if kids.include?(".keep") && kids.size > 1
      File.delete(File.join(dir, ".keep"))
    end
    kids.each do |c|
      next if c == "build" && rel.empty?
      p = rel.empty? ? c : File.join(rel, c)
      convert_prune_keeps(root, p) if File.directory?(File.join(root, p))
    end
  end

  # ---- the Gemfile -----------------------------------------------------------------

  # Writes DEST's Gemfile from SRC's: gems Rusp has built in removed, gems
  # Spinel compiles kept, the rest dropped with the reason. Answers
  # [gem, constant pattern] of the gems that are gone, for the code scan.
  #: (String, String) -> Array[Array[String]]
  def self.convert_gemfile(src, dest)
    path = File.join(src, "Gemfile")
    res = [["", ""]].first(0)
    return res unless File.exist?(path)
    text = File.read(path)
    decls = gems_parse_gemfile(text, src)
    verdict = [["", "", ""]].first(0) # [line number, "keep"/"remove"/"drop"/"replace", note]
    decls.each do |d|
      next if d.name.empty?
      name = d.name
      if DRIVER_GEMS.any? { |g| g[0] == name }
        verdict << [d.line.to_s, "keep", ""] # gems_adapter_fix puts Rusp's adapter gem in its place (convert_adapter_gems)
        next
      end
      pv = integration_providing(name)
      unless pv.nil?
        # Rusp's implementation of the gem's API (integration.rusp `provides`): the line stays
        verdict << [d.line.to_s, "keep", ""]
        $cv_gem_kept << [name, "provided by Rusp (#{pv.dir.delete_prefix(RUSP_HOME + "/")}): #{pv.summary}"]
        next
      end
      compat = integration_replacing(name)
      unless compat[0].empty?
        # a first-party gem with the same API (cli/integrations.rb): the app's calls stay
        verdict << [d.line.to_s, "replace", compat[0]]
        $cv_gem_compat << [name, compat[0], compat[1]]
        next
      end
      if name == "devise" && $cv_devise
        note = "Rusp's authentication took Devise's place (CONVERSION.md, at the top)"
        verdict << [d.line.to_s, "remove", note]
        $cv_gem_removed << [name, note]
        next
      end
      if CONVERT_GEMS_REMOVED.key?(name)
        note = CONVERT_GEMS_REMOVED[name].to_s
        note = GEM_ALTERNATIVES[name].to_s if note.empty?
        note = "Rusp is the framework itself" if note.empty?
        verdict << [d.line.to_s, "remove", note]
        $cv_gem_removed << [name, note]
        next
      end
      if GEM_ALTERNATIVES.key?(name) || CONVERT_GEMS_PORTED.key?(name)
        alt = CONVERT_GEMS_PORTED[name].to_s
        alt = GEM_ALTERNATIVES[name].to_s if alt.empty?
        why = d.note.empty? ? "Rusp does this job under its own API" : d.note
        note = alt.empty? ? why : "#{why}: #{alt}"
        verdict << [d.line.to_s, "drop", note]
        $cv_gem_builtin << [name, alt.empty? ? why : alt]
        $cv_gone_gems << name
        res << [name, convert_gem_constants(name)]
        next
      end
      why = convert_gem_refusal(d, dest)
      if why.empty?
        verdict << [d.line.to_s, "keep", ""]
        how = gems_spinel_provided?(name) ? "Spinel's own library" : "Spinel compiles it"
        $cv_gem_kept << [name, d.groups.include?("default") ? how : "#{how} (#{d.groups.join(", ")})"]
      else
        verdict << [d.line.to_s, "drop", why]
        $cv_gem_dropped << [name, why]
        $cv_gone_gems << name
        res << [name, convert_gem_constants(name)]
      end
    end
    out = [""].first(0)
    out << "# Gems compiled into the binary with the app (only gems Spinel can\n"
    out << "# compile; see `rusp gems:check` and docs/tooling.md, \"Gems\"). Converted by\n"
    out << "# rusp convert: CONVERSION.md lists the gems it removed, and what the app used them for.\n"
    n = 0
    text.each_line do |line|
      n += 1
      code = gen_strip_comment(line.chomp).strip
      v = verdict.find { |x| x[0] == n.to_s }
      if v
        case v[1]
        when "remove", "drop"
          out.pop while !out.empty? && out.last.to_s.lstrip.start_with?("#") && !out.last.to_s.start_with?("# rusp:")  && out.size > 3
          next
        when "replace"
          ind = line[/\A\s*/].to_s
          grp = code[/,\s*(groups?:\s*(?:\[[^\]]*\]|%i\[[^\]]*\]|:\w+))/, 1].to_s
          was = code[/\Agem\s*\(?\s*["']([\w.-]+)["']/, 1].to_s
          out << "#{ind}gem \"#{v[2]}\"#{grp.empty? ? "" : ", " + grp} # rusp: in place of #{was}, with its API\n"
          next
        end
        out << line
        next
      end
      if code.match?(/\A(git_source|ruby)\b/)
        next
      end
      cm = line.match(/\A\s*#\s*gem\s+["']([\w.-]+)["']/)
      if cm && CONVERT_GEMS_REMOVED.key?(cm[1].to_s)
        # a commented-out suggestion of a gem Rusp has built in
        out.pop while out.size > 3 && out.last.to_s.lstrip.start_with?("#") && !out.last.to_s.lstrip.start_with?("# rusp:")
        next
      end
      out << line
    end
    gem_out = convert_dev_group(convert_drop_empty_groups(out.join))
    File.write(File.join(dest, "Gemfile"), gem_out)
    $cv_rewritten << ["Gemfile", "#{$cv_gem_kept.size} kept, #{$cv_gem_compat.size} as Rusp-compatible gems, #{$cv_gem_removed.size} removed (built in), #{$cv_gem_builtin.size} dropped for Rusp's built-in tools, #{$cv_gem_dropped.size} dropped (no Rusp equivalent)"]
    res
  end

  # Why a gem cannot be kept ("" = Spinel compiles it): not installed, a C
  # extension, a part of the old framework among its dependencies, or a
  # refusal of the scan or of Spinel's probe.
  #: (RuspCLI::GemDecl, String) -> String
  def self.convert_gem_refusal(d, dest)
    return d.note unless d.note.empty?
    errors = [""].first(0)
    notes = [""].first(0)
    found = gems_resolve(dest, [d], ["*"], errors, notes)
    unless errors.empty?
      e = errors[0].to_s
      m = e.match(/\AMISSING\s+([\w.-]+).*?needed by ([^:]+):\s*(.*)\z/)
      if m && m[1].to_s != d.name
        return "its dependency #{m[1]} is not installed here (#{m[3].to_s.split(".").first})"
      end
      return "not installed here: `gem install #{d.name}`, or vendor it under vendor/gems/#{d.name}-VERSION/" if m
      return e.sub(/\A[A-Z]+\s+/, "")
    end
    top = found.find { |g| g.name == d.name }
    return "not found" if top.nil?
    rails = found.find { |g| g.name != d.name && CONVERT_GEMS_REMOVED.key?(g.name) && GEM_ALTERNATIVES.key?(g.name) && %w[railties actionpack actionview activerecord activesupport activemodel activejob actioncable].include?(g.name) }
    return "a plugin of the old framework (it depends on #{rails.name})" unless rails.nil?
    return "" if top.bundled # Spinel's own library
    cext = found.find { |g| !g.cext.empty? }
    unless cext.nil?
      return cext.name == d.name ? "a C extension: #{cext.cext}; Spinel compiles Ruby only" : "its dependency #{cext.name} is a C extension"
    end
    gems_scan(found, gems_app_sources(dest))
    # Spinel's probe only for a gem the source scan did not already refuse
    bad = found.find { |g| gems_blocked?(g) }
    gems_probe(top, found) if bad.nil? && !top.dir.empty?
    bad = found.find { |g| gems_blocked?(g) } if bad.nil?
    unless bad.nil?
      first = (bad.spinel + bad.refused).first.to_s
      first = first.strip
      first = first[0, 200].to_s.sub(/\s+\S*\z/, "") + "..." if first.length > 200
      by = bad.spinel.empty? ? "refused by the source scan" : "refused by Spinel"
      return "#{bad.name == d.name ? "" : "its dependency #{bad.name}: "}#{by}#{first.empty? ? "" : " (#{first})"}"
    end
    ""
  end

  # The database driver gems as Rusp's adapter gems (gem "sqlite3" ->
  # gem "rusp_sqlite"), and the adapter gem config/database.yml needs when
  # the Gemfile names none: cli/gems.rb's gems_adapter_fix, once the app's
  # database.yml is in place.
  #: (String) -> void
  def self.convert_adapter_gems(dest)
    done = gems_adapter_fix(dest)
    return if done.empty?
    done.each do |l|
      if (m = l.match(/gem "([\w-]+)" -> gem "([\w-]+)"/))
        $cv_gem_replaced << [m[1].to_s, "gem \"#{m[2]}\": Rusp's adapter, selected by config/database.yml"]
      elsif (m = l.match(/added gem "([\w-]+)" \(the ([\w]+) adapter\)/))
        $cv_gem_replaced << ["(none)", "gem \"#{m[1]}\" added: config/database.yml uses #{m[2]}"]
      end
    end
    r = $cv_rewritten.find { |x| x[0] == "Gemfile" }
    r[1] = r[1].to_s + ", #{done.size} adapter gem line#{done.size == 1 ? "" : "s"} (#{$cv_gem_replaced.map { |x| x[1].to_s.split(":").first }.join(", ")})" unless r.nil?
  end

  # The gem of each Rusp tool config/routes.rb mounts (mount Rusp::Admin:
  # rusp_admin), and rusp_auth for a Devise app's authentication, in the
  # Gemfile: a mount whose gem is missing stops the build. A mount for
  # development only (`if Rusp.env.development?`) puts its gem in the
  # development group.
  #: (String) -> void
  def self.convert_tool_gems(dest)
    gemfile = File.join(dest, "Gemfile")
    routes = File.join(dest, "config/routes.rb")
    return unless File.exist?(gemfile) && File.exist?(routes)
    want = [["", false]].first(0)
    File.read(routes).each_line do |l|
      code = gen_strip_comment(l)
      m = code.match(/\A\s*mount\s+(Rusp::\w+)\b/)
      next if m.nil?
      t = $rusp_cli_tools.find { |x| x[0].to_s == m[1].to_s }
      want << [t[2].to_s, code.match?(/\bif\s+Rusp\.env\.development\?/)] unless t.nil? || t[2].to_s.empty?
    end
    want << ["rusp_auth", false] if $cv_devise
    s = File.read(gemfile)
    have = s.scan(/^\s*gem\s*\(?\s*["']([\w.-]+)["']/).map { |x| x[0].to_s }
    added = [""].first(0)
    want.each do |g, dev_only|
      next if have.include?(g) || added.include?(g)
      added << g
      line = "gem \"#{g}\" # (rusp convert: config/routes.rb mounts its tool)\n"
      m = s.match(/^group\s*\(?\s*:development\s*\)?\s+do[ \t]*\n/)
      s = if dev_only && m
            s[0, m.end(0)].to_s + "  " + line + s[m.end(0)..].to_s
          elsif (src = s.match(/^source\b.*\n/))
            s[0, src.end(0)].to_s + "\n" + line + s[src.end(0)..].to_s
          else
            line + s
          end
    end
    return if added.empty?
    File.write(gemfile, s.gsub(/\n{3,}/, "\n\n"))
    $cv_notes << "tool gems added for the tools config/routes.rb mounts: #{added.join(", ")}"
    r = $cv_rewritten.find { |x| x[0] == "Gemfile" }
    r[1] = r[1].to_s + ", #{added.join(", ")} added (the tools config/routes.rb mounts)" unless r.nil?
  end

  # The development gems `rusp new` writes (rusp lint, rusp console, rusp
  # lsp): added to the Gemfile's `group :development do` when one is left,
  # else as that group at the end. Gems the Gemfile already names stay as
  # they are.
  #: (String) -> String
  def self.convert_dev_group(s)
    want = NEW_APP_DEV_GROUP[/group :development do\n(.*?)^end\n/m, 1].to_s.scan(/gem "([\w-]+)"/).map { |m| m[0].to_s }
    have = s.scan(/^\s*gem\s*\(?\s*["']([\w.-]+)["']/).map { |m| m[0].to_s }
    add = want.reject { |g| have.include?(g) }
    return s if add.empty?
    lines = add.map { |g| "  gem \"#{g}\"\n" }.join
    m = s.match(/^group\s*\(?\s*:development\s*\)?\s+do[ \t]*\n/)
    return s[0, m.end(0)].to_s + lines + s[m.end(0)..].to_s unless m.nil?
    s + (s.end_with?("\n\n") ? "" : "\n") + "# Tools for development, never in the release binary: rusp lint, reload on\n" \
      "# save in rusp server, rusp console, rusp lsp (editors).\ngroup :development do\n" + lines + "end\n"
  end

  # Group blocks left with no gem line.
  #: (String) -> String
  def self.convert_drop_empty_groups(s)
    out = s
    while true
      o2 = out.gsub(/^[ \t]*group\b[^\n]*\bdo[ \t]*\n(?:[ \t]*\n)*[ \t]*end[ \t]*\n/, "")
      break if o2 == out
      out = o2
    end
    out.gsub(/\n\n\n+/, "\n\n")
  end

  #: (String) -> String
  def self.convert_gem_constants(name)
    c = CONVERT_GEM_CONSTANTS[name].to_s
    return c unless c.empty?
    base = name.gsub("-", "_")
    out = [camelize(base)]
    # ruby_llm -> RubyLLM too (short parts as acronyms); widget_rails ->
    # Widget too (the library a -rails/-ruby gem wraps: widget_rails)
    acr = base.split("_").map { |p| p.length <= 3 && p.length > 1 ? p.upcase : camelize(p) }.join
    out << acr unless out.include?(acr)
    core = base.sub(/_(rails|ruby|rb|client|sdk)\z/, "")
    out << camelize(core) if core != base && !core.empty? && !out.include?(camelize(core))
    out.join("|")
  end

  # Does code name one of TOKENS ("A|B|c_")? A token stands as a word: no
  # word character, `:` or `.` before it, and no word character after it
  # unless it ends in "_", "(" or "!".
  #: (String, String) -> bool
  def self.convert_token_hit?(code, tokens)
    tokens.split("|").each do |t|
      next if t.empty?
      from = 0
      while (i = code.index(t, from))
        before = i == 0 ? "" : code[i - 1].to_s
        after = code[i + t.length].to_s
        ok_before = before.empty? || !t[0].to_s.match?(/\w/) || !before.match?(/[\w:.]/)
        ok_after = t.end_with?("_") || t.end_with?("(") || t.end_with?("!") || after.empty? || !after.match?(/\w/)
        return true if ok_before && ok_after
        from = i + 1
      end
    end
    false
  end

  # ---- scans of the result ---------------------------------------------------------

  # What still needs a human, found in DEST's code: calls into gems that
  # are gone, templates Rusp does not compile, lib/ not being autoloaded.
  #: (String, Array[Array[String]]) -> void
  def self.convert_scan(dest, gems)
    folders = [""].first(0)
    convert_app_folder_globs.each { |g| Dir.glob(File.join(dest, g, "**/*.{rb,erb}")).each { |f| folders << f } }
    files = (Dir.glob(File.join(dest, "app/**/*.{rb,erb}")) + folders + Dir.glob(File.join(dest, "lib/**/*.{rb,rake}")) +
             Dir.glob(File.join(dest, "config/**/*.rb")) + Dir.glob(File.join(dest, "test/**/*.rb")) +
             Dir.glob(File.join(dest, "db/seeds.rb"))).sort
    gems.each do |g|
      files.each do |f|
        rel = f.delete_prefix(dest + "/")
        n = 0
        File.read(f).each_line do |l|
          n += 1
          code = gen_strip_comment(l.chomp)
          next unless convert_token_hit?(convert_blank_strings(code), g[1].to_s)
          convert_human("#{rel}:#{n}", code.strip[0, 100].to_s, "uses the #{g[0]} gem (dropped from the Gemfile): #{convert_gem_fix(g[0])}")
          ($cv_gem_uses[g[0].to_s] ||= [""].first(0)) << "#{rel}:#{n}"
        end
      end
    end
    Dir.glob(File.join(dest, "app/views/**/*.{haml,slim,builder}")).sort.each do |f|
      convert_human(f.delete_prefix(dest + "/") + ":1", File.extname(f) + " template", "Rusp compiles .erb templates: rewrite it as ERB")
    end
    # lib/ is on the require path, but only app/ is loaded: a lib file
    # nothing requires is never compiled in
    all = files.map { |f| File.read(f) }.join("\n")
    # (config.autoload_lib: rusp build compiles lib/ but the folders it ignores)
    autoload = rails_path_config(dest).find { |p| p[0] == "lib" }
    skip = autoload.nil? ? [""].first(0) : autoload[1].to_s.split
    Dir.glob(File.join(dest, "lib/**/*.rb")).sort.each do |f|
      feature = f.delete_prefix(File.join(dest, "lib") + "/").delete_suffix(".rb")
      next if !autoload.nil? && skip.none? { |x| feature == x || feature.start_with?(x + "/") }
      next if all.include?("\"#{feature}\"") || all.include?("'#{feature}'") || all.include?(File.basename(feature) + "\"")
      convert_human(f.delete_prefix(dest + "/") + ":1", "a lib/ file nothing requires",
                    "Rusp compiles app/ and what it requires: add `require \"#{feature}\"` where it is used (lib/ is on the require path)")
    end
  end

  # A line of code with the text of its quoted strings blanked out (an
  # interpolation's code is kept): a gem's name in a message is not a call.
  #: (String) -> String
  def self.convert_blank_strings(code)
    out = +""
    quote = ""
    depth = 0
    i = 0
    while i < code.length
      ch = code[i].to_s
      if quote.empty?
        if (ch == "\"" || ch == "'") && !(i > 0 && code[i - 1].to_s == "?")
          quote = ch
        end
        out << ch
      elsif depth > 0
        depth += 1 if ch == "{"
        depth -= 1 if ch == "}"
        out << ch
      elsif ch == "\\"
        out << "  "
        i += 1
      elsif ch == quote
        quote = ""
        out << ch
      elsif quote == "\"" && ch == "#" && code[i + 1].to_s == "{"
        depth = 1
        out << "\#{"
        i += 1
      else
        out << " "
      end
      i += 1
    end
    out
  end

  #: (String) -> String
  def self.convert_gem_fix(name)
    alt = CONVERT_GEMS_PORTED[name].to_s
    alt = GEM_ALTERNATIVES[name].to_s if alt.empty?
    alt.empty? ? "replace the call (or vendor a version Spinel compiles)" : alt
  end

  # ---- the build check ---------------------------------------------------------------

  # `rusp build` on DEST, in its own process; its problems become
  # [kind, file:line, message] entries.
  #: (String) -> void
  def self.convert_check(dest)
    Dir.chdir(dest)
    out = capture(self_command + ["build"]).dup.force_encoding("UTF-8").scrub("?") # (its ✓ and ✗ under any locale)
    say out if $cv_verbose
    File.write(File.join(dest, "#{gen_dir}/convert-check.log"), out) if Dir.exist?(File.join(dest, gen_dir))
    $cv_built = out.include?("       built  ") ? "yes" : "no"
    if $cv_built == "yes"
      convert_boot_check(dest)
      return
    end
    pending = "" # an `error: ...` line of rusp build's report, until its `--> file:line`
    out.each_line do |raw|
      l = raw.chomp.gsub(/\e\[[\d;]*m/, "")
      if (m = l.match(/\Aerror: (.*)\z/))
        $cv_check << ["Spinel refusal", "", pending] unless pending.empty?
        pending = m[1].to_s
      elsif !pending.empty? && (m = l.match(/\A\s+--> ([^:\s]+):(\d+)/))
        $cv_check << ["Spinel refusal", "#{convert_build_path(m[1].to_s, dest)}:#{m[2]}", pending]
        pending = ""
      elsif l.match?(/\ASpinel refused \d+ construct/) || l.match?(/\Arusp: compiling /)
        next # (the report's closing line; SQLite compiled once)
      elsif (m = l.match(/\Aspinel: ([^:]+\.rb):(\d+)(?::\d+)?: (.*)\z/))
        next if m[3].to_s.start_with?("warning:")
        $cv_check << ["Spinel refusal", "#{convert_build_path(m[1].to_s, dest)}:#{m[2]}", m[3].to_s]
      elsif (m = l.match(/\Aspinel: (internal error|error)[: ]+(.*)\z/))
        $cv_check << ["Spinel error", "", m[2].to_s]
      elsif (m = l.match(/\Arusp: ([\w\/.-]+\.(?:rb|erb|yml)):(\d+): (.*)\z/))
        $cv_check << ["build step", "#{convert_build_path(m[1].to_s, dest)}:#{m[2]}", m[3].to_s]
      elsif (m = l.match(/\Arusp: ([\w\/.-]+\.(?:rb|erb|yml)): (.*)\z/))
        $cv_check << ["build step", convert_build_path(m[1].to_s, dest), m[2].to_s] unless m[2].to_s.include?("settings Rusp does not use")
      elsif (m = l.match(/\A(\/[^:]+):(\d+)(?::\d+)?: error: (.*)\z/))
        $cv_check << ["C compiler", "#{convert_build_path(m[1].to_s, dest)}:#{m[2]}", m[3].to_s]
      elsif l.match?(/\A\s+REFUSED\s+/)
        $cv_check << ["gem refused", "Gemfile", l.strip.delete_prefix("REFUSED").strip]
      elsif (m = l.match(/\Arusp: (.*)\z/))
        msg = m[1].to_s
        next if msg == "compilation failed" || msg.include?("settings Rusp does not use")
        $cv_check << ["build step", "", msg]
      end
    end
    $cv_check << ["Spinel refusal", "", pending] unless pending.empty?
    if $cv_check.empty?
      $cv_check << ["build step", "", out.split("\n").last(3).join(" / ")]
    end
  end

  # The built binary started once (`bin/<app> routes` loads every class,
  # as the server does): a class-body call Rusp does not define fails here,
  # not at compile time. Its error is put on the line that makes the call.
  #: (String) -> void
  def self.convert_boot_check(dest)
    name = File.basename(dest).gsub(/[^a-zA-Z0-9_-]/, "_")
    bin = BIN_SCRIPTS.include?(name) ? File.join(dest, gen_dir, name) : File.join(dest, "bin", name)
    return unless File.exist?(bin)
    had = ENV["SECRET_KEY_BASE"].to_s
    ENV["SECRET_KEY_BASE"] = "0" * 64 if had.empty?
    out = capture([bin, "routes"])
    ENV.delete("SECRET_KEY_BASE") if had.empty?
    err = out.lines.find { |l| l.match?(/\((NoMethodError|NameError|ArgumentError|TypeError|RuntimeError|[A-Z]\w*Error)\)\s*\z/) }
    return if err.nil?
    $cv_built = "no"
    msg = err.to_s.strip
    where = ""
    m = msg.match(/undefined (?:method|local variable or method) '([\w?!]+)'/)
    m = msg.match(/uninitialized constant ([\w:]+)/) if m.nil?
    unless m.nil?
      word = m[1].to_s
      (Dir.glob(File.join(dest, "app/**/*.rb")).sort + Dir.glob(File.join(dest, "config/**/*.rb")).sort).each do |f|
        next unless where.empty?
        n = 0
        File.read(f).each_line do |l|
          n += 1
          next unless where.empty?
          where = "#{f.delete_prefix(dest + "/")}:#{n}" if convert_token_hit?(gen_strip_comment(l.chomp), word)
        end
      end
    end
    $cv_check << ["at boot (bin/#{name} routes)", where, msg]
  end

  # A path of the build as the app's file: tmp/rusp/models/x.rb is
  # app/models/x.rb (the build keeps line numbers), and so on.
  #: (String, String) -> String
  def self.convert_build_path(path, dest)
    p = path.delete_prefix(dest + "/")
    [["#{gen_dir}/models/", "app/models/"], ["#{gen_dir}/controllers/", "app/controllers/"], ["#{gen_dir}/migrate/", "db/migrate/"],
     ["#{gen_dir}/environments/", "config/environments/"], ["#{gen_dir}/initializers/", "config/initializers/"]].each do |pair|
      return pair[1].to_s + p.delete_prefix(pair[0].to_s) if p.start_with?(pair[0].to_s)
    end
    return "config/application.rb" if p == "#{gen_dir}/application.rb"
    p
  end

  # A suggested fix for a problem of the build.
  #: (String) -> String
  def self.convert_fix_for(msg)
    return "keep the String (compare Strings, key the Hash by Strings): a Symbol made at run time switches the whole program to dynamic dispatch" if msg.include?("to_sym on a runtime String")
    return "define the methods in the object's class (or a module it includes)" if msg.include?("class << on an object")
    return "a method name chosen at run time: call the methods by name (a `case` over the names)" if msg.match?(/\b(send|define_method|method_missing|instance_variable_get|const_get|constantize)\b.*runtime metaprogramming/)
    add = msg[/add `[^`]+`/].to_s
    return add + " at the top of the file" unless add.empty?
    hint = msg[/\((write [^()]*|use [^()]*)\)\s*\z/, 1].to_s
    return hint unless hint.empty?
    return "the constant comes from a gem or a part of the old framework Rusp does not have: replace the call, or remove it" if msg.match?(/uninitialized constant|undefined constant|unknown constant/i)
    return "a method Rusp does not define: replace the call with Rusp's (see the guides in docs/), or define it in the app" if msg.match?(/undefined method|no method|unknown method/i)
    return "code evaluated at run time: write the literal form (a `case` over names, a block)" if msg.match?(/\beval\b|instance_eval|class_eval/)
    return "a file loaded by a computed path: require it literally" if msg.match?(/require|load/)
    return "the class graph must be fixed at compile time: include a named module" if msg.match?(/include|extend|prepend/)
    "see docs/migrating.md (What to edit) and Spinel's limitations"
  end

  # ---- the report ----------------------------------------------------------------------

  #: (String, String) -> String
  def self.convert_report_md(src_arg, dest_arg)
    md = +"# Conversion to Rusp\n\n"
    md << "`rusp convert #{src_arg} #{dest_arg}` wrote this app from the one in `#{$cv_src}` (left unchanged).\n\n"
    if $rusp_new_skip_tools.include?("auth") && !convert_own_users?($cv_src)
      md << "The app has no users, so it gets none: the new app started as `rusp new --skip-auth` writes it " \
            "(no users table, sign-in controllers, views or their tests; the admin panel, if mounted, is behind HTTP Basic: config/admin.rb).\n\n"
    elsif $rusp_new_skip_tools.include?("auth")
      md << "The app has its own users, so it keeps its own sign-in: the new app started as `rusp new --skip-auth` writes it " \
            "(no second users table, sign-in controllers or views; the admin panel, if mounted, is behind HTTP Basic: config/admin.rb).\n\n"
    elsif $cv_devise
      md << "The app signed users in with Devise: Rusp's own authentication (what `rusp new` writes) took its place, at Devise's paths " \
            "(/users/sign_in, /users/sign_up, /users/password) and under Devise's route names; a migration renames encrypted_password " \
            "to password_digest (both bcrypt: existing passwords still sign in). \"To check\" lists what it does not carry over.\n\n"
    end
    md << "| | |\n|---|---|\n"
    md << "| Files copied as they were | #{$cv_copied.size} |\n"
    md << "| Files rewritten | #{$cv_rewritten.size} |\n"
    md << "| Left out | #{$cv_left.size} |\n"
    md << "| Rusp's own file kept instead | #{$cv_rusp.size} |\n"
    md << "| Gems kept / as Rusp-compatible gems / removed (built in) / dropped for Rusp's built-in tools / dropped (no Rusp equivalent) | " \
          "#{$cv_gem_kept.size} / #{$cv_gem_compat.size} / #{$cv_gem_removed.size} / #{$cv_gem_builtin.size} / #{$cv_gem_dropped.size} |\n"
    md << "| Database driver gems as Rusp's adapter gems | #{$cv_gem_replaced.size} |\n" unless $cv_gem_replaced.empty?
    md << "| Settings Rusp does not use, removed | #{$cv_settings.size} |\n"
    md << "| Needs a human | #{$cv_human.size + $cv_check.size} |\n"
    md << "| `rusp build` | #{$cv_built == "yes" ? "builds" : $cv_built == "no" ? "does not build yet (#{$cv_check.size} problem#{$cv_check.size == 1 ? "" : "s"})" : "not run (--no-check)"} |\n\n"
    md << "## Needs a human\n\n"
    if $cv_human.empty? && $cv_check.empty?
      md << "Nothing.\n\n"
    else
      unless $cv_check.empty?
        md << "### What `rusp build` refused\n\nThe build stops at the first step that fails, so fixing these can show more. Run `rusp build` again after each round.\n\n"
        convert_kinds.each do |k|
          items = $cv_check.select { |c| c[0] == k }
          next if items.empty?
          md << "**#{k}** (#{items.size})\n\n| Where | Problem | Suggested fix |\n|---|---|---|\n"
          items.each { |c| md << "| #{convert_md(c[1].empty? ? "-" : c[1])} | #{convert_md(c[2])} | #{convert_md(convert_fix_for(c[2]))} |\n" }
          md << "\n"
        end
      end
      unless $cv_human.empty?
        md << "### Found by the conversion\n\n| Where | What | Suggested fix |\n|---|---|---|\n"
        $cv_human.each { |h| md << "| #{convert_md(h[0])} | `#{convert_md(h[1]).gsub("`", "'")}` | #{convert_md(h[2])} |\n" }
        md << "\n"
      end
    end
    checks = convert_to_check
    unless checks.empty?
      md << "## To check\n\nNothing here stops the app from building and running; it works differently, or was not carried over:\n\n"
      checks.each { |c| md << "* #{c}\n" }
      md << "\n"
    end
    md << "## Rewritten\n\n"
    if $cv_rewritten.empty?
      md << "Nothing.\n\n"
    else
      md << "| File | What changed |\n|---|---|\n"
      $cv_rewritten.each { |r| md << "| #{convert_md(r[0])} | #{convert_md(r[1])} |\n" }
      md << "\n"
    end
    md << "## Gemfile\n\n"
    unless $cv_gem_kept.empty?
      md << "Kept:\n\n"
      $cv_gem_kept.each { |g| md << "* `#{g[0]}`: #{g[1]}\n" }
      md << "\n"
    end
    unless $cv_gem_replaced.empty?
      md << "Database adapter:\n\n| Gem | Now |\n|---|---|\n"
      $cv_gem_replaced.each { |g| md << "| `#{g[0]}` | #{convert_md(g[1])} |\n" }
      md << "\n"
    end
    unless $cv_gem_compat.empty?
      md << "Rusp-compatible gems (the same API, compiled by Spinel; the app's calls are unchanged):\n\n| Gem | Now |\n|---|---|\n"
      $cv_gem_compat.each { |g| md << "| `#{g[0]}` | gem \"#{g[1]}\": #{convert_md(g[2])} |\n" }
      md << "\n"
    end
    unless $cv_gem_removed.empty?
      md << "Removed (Rusp has it built in):\n\n| Gem | In Rusp |\n|---|---|\n"
      $cv_gem_removed.each { |g| md << "| `#{g[0]}` | #{convert_md(g[1])} |\n" }
      md << "\n"
    end
    unless $cv_gem_builtin.empty?
      md << "Dropped for Rusp's built-in tools (the places the app used each are under \"Needs a human\" when its code calls it):\n\n" \
            "| Gem | Rusp's built-in | Used in |\n|---|---|---|\n"
      $cv_gem_builtin.each { |g| md << "| `#{g[0]}` | #{convert_md(g[1])} | #{convert_gem_uses_md(g[0])} |\n" }
      md << "\n"
    end
    unless $cv_gem_dropped.empty?
      md << "Dropped, with no Rusp equivalent (a manual step: remove what used it, or write it in the app):\n\n" \
            "| Gem | Why | Used in |\n|---|---|---|\n"
      $cv_gem_dropped.each { |g| md << "| `#{g[0]}` | #{convert_md(g[1])} | #{convert_gem_uses_md(g[0])} |\n" }
      md << "\n"
    end
    unless $cv_settings.empty?
      md << "## Settings Rusp does not use (removed)\n\n| Where (in the old app) | Setting |\n|---|---|\n"
      $cv_settings.each { |s| md << "| #{s[0]} | `#{s[1]}` |\n" }
      md << "\nThe settings Rusp has are in docs/tooling.md (Environments and configuration).\n\n"
    end
    md << "## Left out\n\n| Path | Why |\n|---|---|\n"
    $cv_left.each { |l| md << "| #{convert_md(l[0])} | #{convert_md(l[1])} |\n" }
    md << "\n"
    unless $cv_rusp.empty?
      md << "## Rusp's own file kept\n\n| Path | Why |\n|---|---|\n"
      $cv_rusp.each { |l| md << "| #{convert_md(l[0])} | #{convert_md(l[1])} |\n" }
      md << "\n"
    end
    md << "## Copied as they were\n\n"
    convert_copied_groups.each { |g| md << "* #{g}\n" }
    md << "\n## Next steps\n\n```sh\ncd #{dest_arg}\nbin/rusp build        # until it builds; the table above lists what to fix\nbin/rusp db:migrate\nbin/rusp server       # http://localhost:3000\nbin/rusp test\n```\n"
    md
  end

  #: () -> Array[String]
  def self.convert_kinds
    ks = [""].first(0)
    $cv_check.each { |c| ks << c[0].to_s unless ks.include?(c[0].to_s) }
    ks
  end

  # The copied files by folder ("app/models (41 files)").
  #: () -> Array[String]
  def self.convert_copied_groups
    groups = [["", ""]].first(0) # [folder, count]
    $cv_copied.each do |f|
      parts = f.split("/")
      key = parts.size <= 2 ? (parts.size == 1 ? "." : parts[0].to_s) : parts[0, 2].to_a.join("/")
      g = groups.find { |x| x[0] == key }
      if g
        g[1] = (g[1].to_i + 1).to_s
      else
        groups << [key, "1"]
      end
    end
    groups.map { |g| "#{g[0] == "." ? "top level" : g[0]} (#{g[1]} file#{g[1] == "1" ? "" : "s"})" }
  end

  #: (String) -> String
  def self.convert_md(s)
    s.gsub("|", "\\|").gsub("\n", " ")
  end

  # What works differently in the new app, or was not carried over, though
  # nothing needs fixing for it to build and run: one line each.
  #: () -> Array[String]
  def self.convert_to_check
    out = [""].first(0)
    st = File.join($cv_src, "storage")
    if Dir.exist?(st) && !Dir.glob(File.join(st, "**/*")).reject { |f| File.directory?(f) || File.basename(f) == ".keep" }.empty?
      out << "storage/ (the SQLite databases and uploads) is not copied: copy it into the new app to keep the data"
    end
    if $cv_left.any? { |l| l[0].to_s.end_with?(".active_storage.rb") }
      out << "attachments live in Rusp's storage_blobs and storage_attachments tables: an old database's active_storage_* rows are not read"
    end
    $cv_devise_notes.each { |n| out << n }
    $cv_rspec_notes.each { |n| out << n }
    if $rusp_new_skip_tools.include?("auth")
      out << "the app keeps its own sign-in; the admin panel, when its routes mount it, is behind HTTP Basic (RUSP_ADMIN_USER, RUSP_ADMIN_PASSWORD)"
    end
    unless $cv_settings.empty?
      out << "#{$cv_settings.size} setting#{$cv_settings.size == 1 ? "" : "s"} Rusp does not use #{$cv_settings.size == 1 ? "was" : "were"} removed (CONVERSION.md lists them with their file:line)"
    end
    unless $cv_gem_dropped.empty?
      out << "#{$cv_gem_dropped.size} gem#{$cv_gem_dropped.size == 1 ? " has" : "s have"} no Rusp equivalent and left the Gemfile: " \
             "#{$cv_gem_dropped.map { |g| g[0] }.join(", ")} (the gems table says where the app used each)"
    end
    out
  end

  # The end: what was done, in a few lines, then what needs a human
  # (file:line and the fix, the first 12; CONVERSION.md has them all), then
  # what to run.
  #: (String, String, Float) -> void
  def self.convert_summary(src_arg, dest_arg, secs)
    say ""
    built = case $cv_built
            when "yes" then "it builds"
            when "no" then "it does not build yet"
            else "not built (--no-check)"
            end
    say "#{paint("Converted", "bold green")} #{src_arg} to #{dest_arg} in #{duration_text(secs)}: #{built}."
    total = $cv_human.size + $cv_check.size
    if total == 0
      say "  Nothing needs a human."
    else
      say ""
      heading("  Needs a human (#{total}):")
      lines = $cv_check.map { |c| [c[1].empty? ? c[0] : c[1], "#{c[2]}: #{convert_fix_for(c[2])}"] } + $cv_human.map { |h| [h[0], h[2]] }
      w = 0
      lines.first(12).each { |l| w = l[0].to_s.length if l[0].to_s.length > w && l[0].to_s.length <= 48 }
      lines.first(12).each { |l| say "    #{l[0].to_s.ljust(w)}  #{dim(l[1].to_s[0, 150].to_s)}" }
      say "    ... #{total - 12} more in CONVERSION.md" if total > 12
    end
    checks = convert_to_check
    unless checks.empty?
      say ""
      heading("  To check (#{checks.size}):")
      checks.each { |c| say "    #{dim("-")} #{c}" }
    end
    steps = ["cd #{dest_arg}"]
    steps << "bin/rusp build        # until it builds" if $cv_built != "yes"
    steps << "bin/rusp db:migrate"
    steps << "bin/rusp server"
    next_steps("Next steps", steps)
  end
end
