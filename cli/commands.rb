# The rest of the command line an app's developers expect (the full list,
# with each command's status, is test/fixtures/rails_commands.txt and the
# table in docs/tooling.md):
#
#   - options of the main commands: rusp new (-d, --skip-*, -j), rusp
#     generate / destroy (field:type:index, --skip-routes, --parent...),
#     rusp server (-e, -d, -P), rusp routes (-g, -c, -E, -u), rusp runner
#     (-e, -), rusp dbconsole (-e, --mode, --header);
#   - more generators: helper, mailbox, scaffold_controller, script,
#     stimulus, application_record;
#   - commands done here: about, notes, stats, secret, log:clear,
#     tmp:clear, middleware, initializers, time:zones, boot,
#     unused_routes, test:<folder>, db:migrate:reset, db:seed:replant,
#     db:system:change (credentials:* are cli/credentials.rb);
#   - commands with nothing to do in a Rusp app answer with one line
#     saying what to use instead, and exit 0 (POINTERS).
module RuspCLI
  # [command, what to use instead]: one line each, printed as
  # "rusp COMMAND: ..." and exit 0.
  POINTERS = [
    ["assets:precompile", "nothing to precompile: rusp build embeds app/assets, app/javascript and public/ in the binary, fingerprinted"],
    ["assets:clobber", "there are no compiled asset files to remove: they live inside bin/<app>, and each rusp build makes a new one"],
    ["assets:clean", "there are no old asset files to clean: each rusp build embeds the current ones in the binary"],
    ["assets:reveal", "the assets are the files under app/assets, app/javascript and public/; rusp build embeds them all"],
    ["assets:reveal:full", "the assets are the files under app/assets, app/javascript and public/; rusp build embeds them all"],
    ["restart", "rusp server reloads on every change; a running bin/<app> restarts in place on SIGHUP (kill -HUP <pid>)"],
    ["tmp:create", "nothing to create: Rusp makes tmp/ and its folders when it first writes there"],
    ["plugin", "gems are plain Ruby compiled into the binary: add one to the Gemfile and check it with rusp gems:check (docs/tooling.md#gems)"],
    ["app:update", "rusp new writes only what a fresh app uses; compare with a fresh `rusp new NAME` to pick up new defaults"],
    ["app:template", "templates are Ruby run with eval, which the compiled rusp command has not; script the changes, or use rusp generate"],
    ["cache_digests:dependencies", "a fragment's cache key holds a digest of all of app/, so there is no per-template dependency tree (docs/caching.md)"],
    ["cache_digests:nested_dependencies", "a fragment's cache key holds a digest of all of app/, so there is no per-template dependency tree (docs/caching.md)"],
    ["dev:cache", "Rusp.cache works in every environment, development included; config/cache.yml picks the store (docs/caching.md)"],
    ["devcontainer", "rusp new writes a Dockerfile that builds the app with Spinel; run rusp itself on the host (docs/deploy.md)"],
    ["importmap:install", "rusp new already writes config/importmap.rb and the javascript_importmap_tags line; pin modules there"],
    ["javascript:install", "import maps need nothing installed; a frontend/ with Vite is installed and built by rusp build (docs/views-and-frontend.md)"],
    ["yarn:install", "import maps need nothing installed; a frontend/ with Vite is installed and built by rusp build (docs/views-and-frontend.md)"],
    ["stimulus:install", "Stimulus is vendored with Rusp and pinned by rusp new; rusp generate stimulus NAME adds a controller"],
    ["stimulus:install:bun", "Stimulus is vendored with Rusp and pinned by rusp new; rusp generate stimulus NAME adds a controller"],
    ["stimulus:install:importmap", "Stimulus is vendored with Rusp and pinned by rusp new; rusp generate stimulus NAME adds a controller"],
    ["stimulus:install:node", "Stimulus is vendored with Rusp and pinned by rusp new; rusp generate stimulus NAME adds a controller"],
    ["stimulus:manifest:display", "no manifest: pin_all_from \"app/javascript/controllers\" in config/importmap.rb loads every controller"],
    ["stimulus:manifest:update", "no manifest: pin_all_from \"app/javascript/controllers\" in config/importmap.rb loads every controller"],
    ["turbo:install", "Turbo is vendored with Rusp: <%= turbo_include_tag %> in the layout loads it (docs/views-and-frontend.md)"],
    ["turbo:install:bun", "Turbo is vendored with Rusp: <%= turbo_include_tag %> in the layout loads it (docs/views-and-frontend.md)"],
    ["turbo:install:importmap", "Turbo is vendored with Rusp: <%= turbo_include_tag %> in the layout loads it (docs/views-and-frontend.md)"],
    ["turbo:install:node", "Turbo is vendored with Rusp: <%= turbo_include_tag %> in the layout loads it (docs/views-and-frontend.md)"],
    ["action_text:install", "has_rich_text needs nothing installed: the HTML is kept in the model's own text column (rusp generate model Post body:rich_text)"],
    ["action_text:install:migrations", "has_rich_text needs no tables of its own: the HTML is kept in the model's own text column"],
    ["action_mailbox:install", "mailboxes need nothing installed: Rusp creates its inbound email table; rusp generate mailbox NAME adds one"],
    ["action_mailbox:install:migrations", "mailboxes need no migrations: Rusp creates its inbound email table itself"],
    ["action_mailbox:ingress:exim", "the mail server POSTs each raw message to /rusp/mailbox/relay (HTTP Basic, RUSP_MAILBOX_PASSWORD); see docs/views-and-frontend.md"],
    ["action_mailbox:ingress:postfix", "the mail server POSTs each raw message to /rusp/mailbox/relay (HTTP Basic, RUSP_MAILBOX_PASSWORD); see docs/views-and-frontend.md"],
    ["action_mailbox:ingress:qmail", "the mail server POSTs each raw message to /rusp/mailbox/relay (HTTP Basic, RUSP_MAILBOX_PASSWORD); see docs/views-and-frontend.md"],
    ["active_storage:install", "attachments need nothing installed: Rusp's own migration creates the storage tables (rusp db:migrate); config/storage.yml picks the service"],
    ["zeitwerk:check", "rusp build compiles every file of the app, so a missing or misnamed constant fails the build; rusp boot builds and boots it"],
    ["query", "rusp runner 'p Post.where(published: true).count' evaluates an expression against the database; rusp dbconsole runs SQL"],
    ["db:encryption:init", "encrypts derives its keys from secret_key_base (rusp credentials:edit), so there are no keys to generate"],
    ["db:fixtures:load", "fixtures load into a fresh database on every rusp test run; development data goes in db/seeds.rb (rusp db:seed)"],
    ["db:environment:set", "Rusp records no environment in the database: RUSP_ENV picks the database at run time"],
    ["db:schema:cache:dump", "the schema is compiled into the binary from db/migrate, so there is no schema cache file"],
    ["db:schema:cache:clear", "the schema is compiled into the binary from db/migrate, so there is no schema cache file"],
    ["db:test:prepare", "rusp test builds a fresh database from the migrations on every run"],
    ["encrypted:edit", "Rusp keeps secrets in one encrypted file: rusp credentials:edit"],
    ["encrypted:show", "Rusp keeps secrets in one encrypted file: rusp credentials:show"],
    ["test:generators", "an app has no generators of its own: Rusp's are built into the rusp command"]
  ]

  # Generators with nothing to generate in a Rusp app: [kind, the line].
  GEN_POINTERS = [
    ["benchmark", "time code with a script run by rusp runner (rusp generate script NAME); there is no benchmark generator"],
    ["generator", "Rusp's generators are built into the rusp command; for your own repeated chores write a task (rusp generate task NAME)"],
    ["jbuilder", "JSON comes from render json: or an API resource (rusp generate serializer NAME attr...)"],
    ["active_record:multi_db", "named databases go in config/database.yml, read by rusp build (docs/data-layer.md#multiple-databases)"],
    ["test_unit", "Rusp's generators write their tests already (test/models, test/controllers, test/system...)"]
  ]

  #: (String) -> String
  def self.pointer_line(cmd)
    POINTERS.each { |p| return p[1].to_s if p[0] == cmd }
    ""
  end

  #: (String) -> String
  def self.gen_pointer_line(kind)
    k = kind.start_with?("test_unit:") ? "test_unit" : kind
    GEN_POINTERS.each { |p| return p[1].to_s if p[0] == k }
    ""
  end

  # ---- generator names --------------------------------------------------------------

  RUBY_KEYWORDS = %w[alias and begin break case class def defined do else elsif end ensure false for if in module next nil
                     not or redo rescue retry return self super then true undef unless until when while yield
                     __file__ __line__ __encoding__ begin_ end_]
  # Names a generated class would take from Ruby or from the framework (and
  # the classes every app has already).
  GEN_TAKEN_NAMES = %w[Object BasicObject Module Class Kernel Comparable Enumerable String Symbol Integer Float Numeric
                       Rational Complex Array Hash Range Regexp Struct Proc Method Exception StandardError Thread Fiber
                       Mutex Queue Process Signal GC Math Random File Dir IO Time Date DateTime Set Marshal ObjectSpace
                       Encoding Data Binding Warning Rusp Rails JSON Base64 Digest SecureRandom ActiveRecord ActiveModel
                       ActiveSupport ActiveJob ActionController ActionDispatch ActionView ActionMailer ActionCable
                       ActiveStorage Minitest Application ApplicationRecord ApplicationController ApplicationJob
                       ApplicationMailer ApplicationCable]
  # How each generator is called (the error of a bad name shows it).
  GEN_EXAMPLES = { "model" => "Article title:string body:text", "scaffold" => "Article title:string body:text",
                   "api" => "Article title:string body:text", "resource" => "Article title:string body:text",
                   "controller" => "Articles index show", "migration" => "AddSkuToProducts sku:string",
                   "mailer" => "Orders confirmation", "job" => "Restock", "channel" => "Chat speak",
                   "task" => "shop count", "admin" => "Article", "listener" => "Signups", "component" => "Badge label",
                   "serializer" => "Article id title" }

  # Why NAME cannot name what `rusp generate KIND` writes ("" when it can):
  # a constant or path name (Article, admin/post, Admin::Post,
  # add_sku_to_products), not a field (title:string), a setting (a=b), a
  # Ruby keyword or a class Ruby or the framework already has.
  #: (String) -> String
  def self.gen_name_problem(name)
    return "a name cannot be empty" if name.empty?
    return "it looks like a field (NAME:TYPE); the name comes first, then the fields" if name.match?(/\A\w+:\w/) && !name.include?("::")
    return "a name has no '='" if name.include?("=")
    segs = name.split(%r{/|::}, -1)
    bad = segs.find { |p| !p.match?(/\A[A-Za-z_][A-Za-z0-9_]*\z/) }
    return "#{bad.empty? ? "an empty part" : "`#{bad}`"} is not a Ruby name (letters, digits and _, not starting with a digit)" unless bad.nil?
    kw = segs.find { |p| RUBY_KEYWORDS.include?(p.downcase) }
    return "`#{kw}` is a Ruby keyword" unless kw.nil?
    cls = camelize(underscore(name))
    return "#{cls} is a class Ruby or Rusp already has" if GEN_TAKEN_NAMES.include?(cls)
    ""
  end

  # Stops `rusp generate KIND NAME` (and `rusp destroy`) on a NAME that
  # cannot be one, before anything is written: what is wrong, and the
  # command's form.
  #: (String, String, String) -> void
  def self.gen_check_name!(verb, kind, name)
    why = gen_name_problem(name)
    return if why.empty?
    die("#{verb} #{kind}: `#{name}` is not a valid name: #{why}\n" \
        "  rusp #{verb} #{kind} #{verb == "destroy" ? GEN_EXAMPLES.fetch(kind, "Name").split.first : GEN_EXAMPLES.fetch(kind, "Name")}")
  end

  # ---- dispatch ------------------------------------------------------------------

  # The commands main has no arm for; false for a name nobody knows.
  #: (Array[String]) -> bool
  def self.more_command(argv)
    cmd = argv[0].to_s
    base = cmd
    arg = ""
    if (m = cmd.match(/\A([\w:]+)\[(.*)\]\z/)) # time:zones[US], assets:clean[3]
      base = m[1].to_s
      arg = m[2].to_s
    end
    rest = argv[1..].to_a.map(&:to_s)
    case base
    when "about" then cmd_about
    when "notes" then cmd_notes(rest)
    when "stats" then cmd_stats
    when "secret" then say(Rusp::Credentials.generate_secret)
    when "log:clear" then cmd_log_clear
    when "tmp:clear" then cmd_tmp_clear
    when "middleware" then cmd_middleware
    when "initializers" then cmd_initializers
    when "time:zones", "time:zones:all", "time:zones:us", "time:zones:local"
      cmd_time_zones(base, arg.empty? ? rest[0].to_s : arg)
    when "boot" then cmd_boot(rest)
    when "unused_routes" then routes_command(["--unused"] + rest)
    when "test:all", "test:db" then run_tests(rest)
    when "test:system", "test:models", "test:controllers", "test:channels", "test:helpers", "test:integration",
         "test:jobs", "test:mailboxes", "test:mailers", "test:units", "test:functionals"
      run_tests(test_folders(base) + rest)
    when "db:migrate:reset" then cmd_db_steps(["db:drop", "db:create", "db:migrate"])
    when "db:seed:replant" then cmd_db_steps(["db:reset"])
    when "db:system:change" then cmd_db_system_change(rest)
    else
      line = pointer_line(base)
      return false if line.empty?
      say "rusp #{base}: #{line}"
    end
    true
  end

  # The folders a test:<name> command runs (rusp test takes folders).
  #: (String) -> Array[String]
  def self.test_folders(cmd)
    case cmd
    when "test:units" then ["test/models", "test/helpers", "test/unit"]
    when "test:functionals" then ["test/controllers", "test/mailers", "test/functional"]
    else ["test/" + cmd.delete_prefix("test:")]
    end
  end

  # ---- rusp new options ------------------------------------------------------------

  $rusp_gen_skip = [""].first(0)     # path prefixes write leaves alone (rusp new --skip-*, rusp generate --skip-*)
  $rusp_gen_skip_routes = false
  $rusp_gen_force = false
  $rusp_gen_keep = false              # rusp generate --skip: a file that exists with other content is kept, quietly
  $rusp_gen_conflicts = [""].first(0) # ...without it: the files kept, which fail the command (gen_conflicts_report)
  $rusp_gen_no_model = false
  $rusp_gen_parent = ""
  $rusp_new_skip_js = false
  $rusp_new_skip_hotwire = false   # rusp new --skip-hotwire: no Turbo, no Stimulus
  $rusp_new_skip_tools = [""].first(0) # rusp new --skip-auth, --skip-admin, --skip-dashboard, --skip-jobs, --skip-mailbox (cli/modules.rb)

  # Files of a new app that nothing in Rusp needs to skip: they are never
  # written (each part is compiled in only when the app uses it).
  NEW_NOTHING_TO_SKIP = %w[--skip-keeps --skip-action-mailer -M --skip-action-mailbox --skip-action-text --skip-active-job
                           --skip-active-storage --skip-action-cable -C --skip-asset-pipeline -A --skip-jbuilder
                           --skip-system-test --skip-bootsnap --skip-dev-gems --skip-thruster --skip-rubocop --skip-brakeman
                           --skip-bundler-audit --skip-kamal --skip-solid --skip-bundle -B --skip-decrypted-diffs --minimal
                           --no-minimal --skip-devcontainer --no-devcontainer --no-api --skip-api -q --quiet -s --skip --no-rc]

  # Options taking a value: "-d X", "--database X" or "--database=X".
  NEW_VALUED = %w[-d --database -c --css -j --js --javascript -m --template -r --ruby -n --name --package-manager --rc]

  # `rusp new NAME [options]` -> ["new", NAME, "--database=X", "--api", "--css=X"]:
  # what the new command reads. The --skip-* options that leave files out
  # are recorded in $rusp_gen_skip; the others print a note.
  #: (Array[String]) -> Array[String]
  def self.new_options(argv)
    name = ""
    out = [""].first(0)
    nothing = [""].first(0)
    i = 1
    while i < argv.size
      a = argv[i].to_s
      i += 1
      unless a.start_with?("-")
        die("rusp new takes one NAME (#{name} and #{a} given)") unless name.empty?
        name = a
        next
      end
      opt = a
      val = ""
      if a.start_with?("--") && a.include?("=")
        opt = a[0, a.index("=").to_i].to_s
        val = a[(a.index("=").to_i + 1)..].to_s
      elsif NEW_VALUED.include?(a)
        val = argv[i].to_s
        i += 1
        die("rusp new: #{a} needs a value (rusp new --help)") if val.empty? || val.start_with?("-")
      end
      case opt
      when "-d", "--database"
        out << "--database=" + (val.start_with?("mariadb") ? "mysql" : val)
      when "--api" then out << "--api"
      when "-c", "--css" then out << "--css=" + val
      when "-j", "--js", "--javascript"
        unless val == "importmap"
          status("note", "--javascript=#{val}: this app uses import maps; a JavaScript frontend built with Vite goes in frontend/ (docs/views-and-frontend.md)")
        end
      when "-G", "--skip-git" then $rusp_gen_skip << ".gitignore"
      when "--skip-docker" then $rusp_gen_skip << "Dockerfile" << ".dockerignore"
      when "--skip-ci" then $rusp_gen_skip << ".github/"
      when "-T", "--skip-test" then $rusp_gen_skip << "test/"
      when "-J", "--skip-js", "--skip-javascript"
        $rusp_gen_skip << "app/javascript/" << "config/importmap.rb"
        $rusp_new_skip_js = true
      when "--skip-hotwire" then $rusp_new_skip_hotwire = true
      when "-O", "--skip-active-record"
        $rusp_gen_skip << "app/models/" << "config/database.yml" << "Gemfile"
        $rusp_new_skip_tools << "auth" << "admin" << "jobs" << "mailbox" # (they keep their data in the database)
      when "--skip-auth", "--skip-authentication" then $rusp_new_skip_tools << "auth"
      when "--skip-admin" then $rusp_new_skip_tools << "admin"
      when "--skip-dashboard" then $rusp_new_skip_tools << "dashboard"
      when "--skip-jobs", "--skip-jobs-monitor" then $rusp_new_skip_tools << "jobs"
      when "--skip-mailbox", "--skip-mail-inbox" then $rusp_new_skip_tools << "mailbox"
      when "--skip-tools" then $rusp_new_skip_tools << "admin" << "dashboard" << "jobs" << "mailbox"
      when "-m", "--template"
        status("note", "--template: templates are Ruby run with eval, which the compiled rusp command has not; script the changes instead")
      when "--dev", "--edge", "--main", "--master", "--no-dev", "--no-edge", "--no-main"
        status("note", "#{opt}: bin/rusp runs the rusp that created the app (RUSP=/path/to/bin/rusp picks another)")
      when "-r", "--ruby" then status("note", "--ruby: a Rusp app runs no Ruby; Spinel compiles it to one binary")
      when "-n", "--name" then status("note", "--name: the app is named after its folder (#{name.empty? ? "NAME" : name})")
      when "--devcontainer" then status("note", "--devcontainer: rusp new writes a Dockerfile; there is no dev container setup")
      when "--package-manager" then status("note", "--package-manager: rusp build picks npm, pnpm, yarn or bun from a frontend/'s lockfile")
      when "--rc" then status("note", "--rc: rusp new reads no options file")
      when "-f", "--force" then die("rusp new: --force: the folder must not exist yet")
      when "-p", "--pretend" then die("rusp new: --pretend is not supported (nothing was created)")
      else
        die("rusp new: unknown option #{a} (rusp new --help)") unless NEW_NOTHING_TO_SKIP.include?(opt)
        nothing << opt if opt.start_with?("--skip-") || opt.length == 2 && opt != "-q" && opt != "-s"
      end
    end
    unless nothing.empty?
      status("note", "nothing to skip for #{nothing.join(", ")}: a fresh Rusp app has none of those files (each part is compiled in when the app uses it)")
    end
    return ["new"] if name.empty?
    why = new_app_name_problem(name)
    die("rusp new: #{name.inspect} is not a valid app name: #{why}\nusage: rusp new NAME [--api] [--database=sqlite3|postgresql|mysql]") unless why.empty?
    ["new", name] + out
  end

  # Names rusp new refuses: they are commands, or the app's module
  # (config/application.rb) would be a constant Ruby or Rusp defines.
  NEW_RESERVED_NAMES = %w[application destroy plugin runner test rusp rails active_record active_model active_support
                          active_job action_controller action_dispatch action_view action_mailer action_cable
                          abstract_controller rack turbo i18n minitest zeitwerk]

  # Why NAME cannot be an app's name ("" when it can): letters, digits, _
  # and -, starting with a letter, and not a reserved name.
  #: (String) -> String
  def self.new_app_name_problem(name)
    return "use only letters, digits, _ and - (options go after the name, as separate words)" unless name.match?(/\A[A-Za-z0-9_-]+\z/)
    return "it must start with a letter" unless name.match?(/\A[A-Za-z]/)
    mod = camelize(name.tr("-", "_").downcase)
    return "it is a reserved name" if NEW_RESERVED_NAMES.include?(name.tr("-", "_").downcase)
    return "its module, #{mod}, is a constant Ruby already defines" if Object.const_defined?(mod, false) && Object.const_get(mod).is_a?(Module)
    ""
  end

  # After rusp new: --skip-javascript also takes the import map tag out of
  # the layout.
  #: () -> void
  def self.new_finish
    return unless $rusp_new_skip_js
    [["app/views/layouts/application.html.erb", "javascript_importmap_tags"]].each do |f|
      next unless File.exist?(f[0].to_s)
      src = File.read(f[0].to_s)
      kept = src.lines.reject { |l| l.include?(f[1].to_s) }.join
      File.write(f[0].to_s, kept) unless kept == src
    end
  end

  # Is path one an option asked to leave out? (write calls it.)
  #: (String) -> bool
  def self.gen_skipped?(path)
    $rusp_gen_skip.any? { |p| path == p || (p.end_with?("/") && path.start_with?(p)) }
  end

  # ---- rusp generate options and field syntax --------------------------------------

  # rusp generate KIND NAME [args] [options]: the options set what is left
  # out or changed; answers the other arguments.
  #: (Array[String]) -> Array[String]
  def self.gen_options(args)
    out = [""].first(0)
    i = 0
    while i < args.size
      a = args[i].to_s
      i += 1
      unless a.start_with?("-")
        out << a
        next
      end
      opt = a.include?("=") ? a[0, a.index("=").to_i].to_s : a
      val = a.include?("=") ? a[(a.index("=").to_i + 1)..].to_s : ""
      case opt
      when "--skip-routes", "--no-routes" then $rusp_gen_skip_routes = true
      when "--skip-migration", "--no-migration" then $rusp_gen_skip << "db/migrate/"
      when "--skip-test", "--no-test", "--skip-test-framework", "--no-test-framework" then $rusp_gen_skip << "test/"
      when "--test-framework"
        $rusp_gen_skip << "test/" if val.empty? || val == "false" || val == "none"
      when "--skip-fixture", "--no-fixture" then $rusp_gen_skip << "test/fixtures/"
      when "--skip-system-tests", "--no-system-tests" then $rusp_gen_skip << "test/system/"
      when "--skip-template-engine", "--no-template-engine" then $rusp_gen_skip << "app/views/"
      when "-f", "--force" then $rusp_gen_force = true
      when "--parent"
        if val.empty?
          val = args[i].to_s
          i += 1
        end
        die("rusp generate: --parent needs a class name (--parent=Account)") if val.empty? || val.start_with?("-")
        $rusp_gen_parent = val
        $rusp_gen_skip << "db/migrate/" << "test/fixtures/" # the parent's table holds the rows
      when "-p", "--pretend"
        say "rusp generate: --pretend is not supported; nothing was generated (rusp destroy KIND NAME undoes a generator)"
        exit(0)
      when "-s", "--skip" then $rusp_gen_keep = true
      when "-q", "--quiet", "--skip-collision-check", "--skip-helper", "--no-helper", "--skip-assets", "--no-assets",
           "--skip-jbuilder", "--no-jbuilder", "--skip-namespace", "--skip-resource-route", "--skip-stylesheets", "--no-stylesheets",
           "--skip-javascripts", "--no-javascripts", "--skip-timestamps", "--no-skip-routes"
        # Rusp's generators write no helpers, assets or jbuilder files
        nil
      else
        die("rusp generate: unknown option #{a} (rusp generate --help)")
      end
    end
    out
  end

  # A model's superclass: ApplicationRecord, or --parent.
  #: () -> String
  def self.gen_parent
    $rusp_gen_parent.empty? ? "ApplicationRecord" : camelize($rusp_gen_parent)
  end

  # "title:string:index", "email:uniq", "price:decimal{10,2}",
  # "author:references{polymorphic}", "password:digest", "body:rich_text"
  # -> [name, type, modifiers], modifiers joined by "," (index, uniq,
  # polymorphic, rich_text). Arguments starting with "-" are options, not fields.
  #: (Array[String]) -> Array[Array[String]]
  def self.parse_field_args(args)
    out = [["", "", ""]].first(0)
    args.each do |a|
      next if a.start_with?("-") || a.empty?
      mods = [""].first(0)
      parts = a.split(":")
      name = parts[0].to_s
      type = "string"
      parts[1..].to_a.each do |p|
        s = p.to_s
        if (m = s.match(/\A(\w+)\{(.*)\}\z/))
          s = m[1].to_s
          if m[2].to_s == "polymorphic"
            mods << "polymorphic"
          else
            status("note", "#{a}: column options {#{m[2]}} are not generated; add them to the migration")
          end
        end
        if s == "index" || s == "uniq"
          mods << s
        elsif s == "rich_text"
          type = "text"
          mods << "rich_text"
        elsif !s.empty?
          type = s
        end
      end
      out << [name, type, mods.join(",")]
    end
    out
  end

  #: (Array[String], String) -> bool
  def self.field_mod?(f, mod)
    f[2].to_s.split(",").include?(mod)
  end

  # Fields that are not a plain column: no presence validation, no fixture
  # value, no form field (password:digest, token, attachment, attachments).
  #: (Array[String]) -> bool
  def self.field_virtual?(f)
    %w[digest token attachment attachments].include?(f[1].to_s)
  end

  #: (Array[String]) -> bool
  def self.field_reference?(f)
    f[1] == "references" || f[1] == "belongs_to"
  end

  # The model's line for a field: belongs_to, has_secure_password,
  # has_secure_token, has_one_attached, has_many_attached, has_rich_text.
  #: (Array[String]) -> String
  def self.field_model_line(f)
    n = f[0].to_s
    case f[1].to_s
    when "references", "belongs_to" then "  belongs_to :#{n}#{field_mod?(f, "polymorphic") ? ", polymorphic: true" : ""}\n"
    when "digest" then "  has_secure_password#{n == "password" ? "" : " :" + n}\n"
    when "token" then "  has_secure_token#{n == "token" ? "" : " :" + n}\n"
    when "attachment" then "  has_one_attached :#{n}\n"
    when "attachments" then "  has_many_attached :#{n}\n"
    else field_mod?(f, "rich_text") ? "  has_rich_text :#{n}\n" : ""
    end
  end

  # A field's column inside create_table ("" for attachments).
  #: (Array[String]) -> String
  def self.field_column_line(f)
    n = f[0].to_s
    case f[1].to_s
    when "references", "belongs_to" then "    t.references :#{n}, #{field_mod?(f, "polymorphic") ? "polymorphic: true, null: false" : "null: false, foreign_key: true"}\n"
    when "digest" then "    t.string :#{n}_digest\n"
    when "token" then "    t.string :#{n}\n"
    when "attachment", "attachments" then ""
    else "    t.#{f[1]} :#{n}\n"
    end
  end

  # A field's index inside create_table: name:index, name:uniq, token
  # (references are indexed by t.references itself).
  #: (Array[String]) -> String
  def self.field_index_line(f)
    return "" if field_reference?(f) || f[1] == "attachment" || f[1] == "attachments"
    col = f[1] == "digest" ? f[0].to_s + "_digest" : f[0].to_s
    return "    t.index :#{col}, unique: true\n" if field_mod?(f, "uniq") || f[1] == "token"
    return "    t.index :#{col}\n" if field_mod?(f, "index")
    ""
  end

  # rusp generate migration AddXToTable field:type...: one field's lines.
  #: (String, Array[String]) -> String
  def self.field_add_lines(table, f)
    n = f[0].to_s
    case f[1].to_s
    when "references", "belongs_to"
      return "  add_reference :#{table}, :#{n}, #{field_mod?(f, "polymorphic") ? "polymorphic: true, null: false" : "null: false, foreign_key: true"}\n"
    when "attachment", "attachments"
      return "" # attachments live in Rusp's storage tables
    end
    col = f[1] == "digest" ? n + "_digest" : n
    type = f[1] == "digest" || f[1] == "token" ? "string" : f[1].to_s
    s = +"  add_column :#{table}, :#{col}, :#{type}\n"
    if field_mod?(f, "uniq") || f[1] == "token"
      s << "  add_index :#{table}, :#{col}, unique: true\n"
    elsif field_mod?(f, "index")
      s << "  add_index :#{table}, :#{col}\n"
    end
    s
  end

  # ---- more generators -------------------------------------------------------------

  # The generators gen_more does not know. False for an unknown kind.
  #: (String, String, Array[String]) -> bool
  def self.gen_extra(kind, name, rest)
    case kind
    when "helper"
      base = underscore(name).delete_suffix("_helper")
      write("app/helpers/#{base}_helper.rb", "# Methods every view can call.\nmodule #{camelize(base)}Helper\nend\n")
    when "mailbox"
      base = underscore(name).delete_suffix("_mailbox")
      write("app/mailboxes/#{base}_mailbox.rb", <<~RUBY)
        # Inbound mail routed here by Rusp.mailbox_routing in #{app_config_file}.
        class #{camelize(base)}Mailbox < Rusp::Mailbox
          def process
            # mail.subject, mail.from, mail.text_body, mail.attachments
          end
        end
      RUBY
      status("note", "route mail to it in #{app_config_file}: Rusp.mailbox_routing(/\\A#{base}@/i, to: :#{base})")
    when "scaffold_controller"
      $rusp_gen_no_model = true
      $rusp_gen_skip_routes = true
      gen_scaffold(name, parse_fields(rest))
    when "script"
      base = underscore(name).delete_suffix(".rb")
      write("script/#{base}.rb", "# Run with: bin/rusp runner script/#{base}.rb [args]\n# (compiled with the app's models, jobs, mailers and config)\n")
    when "stimulus"
      base = underscore(name).delete_suffix("_controller")
      write("app/javascript/controllers/#{base}_controller.js", <<~JS)
        import { Controller } from "@hotwired/stimulus"

        // Connects to data-controller="#{base.tr("_", "-")}"
        export default class extends Controller {
          connect() {
          }
        }
      JS
      status("note", "no config/importmap.rb: pin_all_from \"app/javascript/controllers\" there loads it") unless File.exist?("config/importmap.rb")
    else
      return false
    end
    true
  end

  #: () -> void
  def self.gen_application_record
    write("app/models/application_record.rb", "class ApplicationRecord < ActiveRecord::Base\n  primary_abstract_class\nend\n")
  end

  # rusp destroy for the kinds gen_extra writes.
  #: (String, String) -> bool
  def self.destroy_extra(kind, name)
    case kind
    when "helper" then remove("app/helpers/#{underscore(name).delete_suffix("_helper")}_helper.rb")
    when "mailbox" then remove("app/mailboxes/#{underscore(name).delete_suffix("_mailbox")}_mailbox.rb")
    when "script" then remove("script/#{underscore(name).delete_suffix(".rb")}.rb")
    when "stimulus" then remove("app/javascript/controllers/#{underscore(name).delete_suffix("_controller")}_controller.js")
    when "application_record", "active_record:application_record" then remove("app/models/application_record.rb")
    when "scaffold_controller"
      plural = pluralize(underscore(name))
      remove("app/controllers/#{plural}_controller.rb")
      %w[index show new edit _form].each { |v| remove("app/views/#{plural}/#{v}.html.erb") }
      remove("test/controllers/#{plural}_controller_test.rb")
      remove("test/system/#{plural}_test.rb")
    else
      return false
    end
    true
  end

  # ---- rusp server options ---------------------------------------------------------

  $rusp_server_daemon = false
  $rusp_server_pidfile = ""

  # An option server_options does not know, at args[i]: how many arguments
  # it took (0: unknown).
  #: (Array[String], Integer) -> Integer
  def self.server_more_option(args, i)
    a = args[i].to_s
    v = args[i + 1].to_s
    opt = a.include?("=") ? a[0, a.index("=").to_i].to_s : a
    val = a.include?("=") ? a[(a.index("=").to_i + 1)..].to_s : v
    used = a.include?("=") ? 1 : 2
    case opt
    when "-e", "--environment"
      die("rusp server: #{opt} needs an environment (rusp server -e production)") if val.empty? || val.start_with?("-")
      ENV["RUSP_ENV"] = val
      used
    when "-d", "--daemon"
      $rusp_server_daemon = true
      1
    when "-P", "--pid"
      die("rusp server: #{opt} needs a file (rusp server -d -P tmp/pids/server.pid)") if val.empty? || val.start_with?("-")
      $rusp_server_pidfile = val
      used
    when "-u", "--using"
      status("note", "#{opt}: Rusp serves with its own server, compiled into the app")
      used
    when "-c", "--config"
      status("note", "#{opt}: there is no rackup file; config/routes.rb and config/application.rb are the app")
      used
    when "-C", "--dev-caching", "--no-dev-caching"
      status("note", "#{opt}: Rusp.cache works in development too (config/cache.yml)")
      1
    when "--early-hints", "--no-early-hints", "--log-to-stdout", "--no-log-to-stdout"
      status("note", "#{opt}: not configurable; rusp server logs to the terminal")
      1
    else 0
    end
  end

  # rusp server -d: the same command in the background (its own process
  # group), output appended to log/<env>.log, its pid in tmp/pids/server.pid
  # (or -P FILE). `kill <pid>` stops it and the app.
  #: (Array[String]) -> void
  def self.server_daemon(args)
    need_app!
    pidfile = $rusp_server_pidfile.empty? ? "tmp/pids/server.pid" : $rusp_server_pidfile
    if File.exist?(pidfile)
      old = File.read(pidfile).strip.to_i
      die("a server is already running (pid #{old}, #{pidfile}); stop it with kill #{old}") if old > 0 && process_alive?(old)
    end
    child = [""].first(0)
    i = 0
    while i < args.size
      a = args[i].to_s
      if a == "-d" || a == "--daemon"
        i += 1
      elsif a == "-P" || a == "--pid"
        i += 2
      else
        child << a unless a.start_with?("--pid=")
        i += 1
      end
    end
    env = ENV["RUSP_ENV"].to_s
    env = "development" if env.empty?
    log = "log/#{env}.log"
    mkdir_p("log")
    mkdir_p(File.dirname(pidfile))
    out = File.open(log, "a")
    # (its own process group, which the terminal's Ctrl-C does not reach;
    # Windows: a new console process group)
    group = windows_host? ? { new_pgroup: true } : { pgroup: true }
    pid = Process.spawn(*self_command, "server", *child, in: File::NULL, out: out, err: out, **group)
    out.close
    File.write(pidfile, "#{pid}\n")
    status("server", "running in the background (pid #{pid}); output in #{log}; stop it with kill #{pid}")
  end

  #: (Integer) -> bool
  def self.process_alive?(pid)
    Process.kill(0, pid)
    true
  rescue StandardError
    false
  end

  # ---- rusp routes -----------------------------------------------------------------

  # rusp routes [-g PATTERN] [-c CONTROLLER] [-E] [-u]
  #: (Array[String]) -> void
  # `rusp routes`: the table the app prints, kept in tmp/rusp/routes.txt
  # under the stamp of the sources it was printed from (cli/devloop.rb,
  # dev_sources_stamp); printed from there, without starting the app, while
  # nothing it comes from changed.
  #: () -> void
  def self.routes_table
    prog = dev_program("app")
    stamp = File.exist?(DEV_SOURCES_STAMP) ? File.read(DEV_SOURCES_STAMP) : ""
    kept = "#{gen_dir}/routes.txt"
    if !stamp.empty? && File.exist?(kept)
      head, body = File.read(kept).split("\n", 2)
      if head == stamp
        print body.to_s
        return
      end
    end
    ENV["RUSP_CLI_REPORT"] = "1" # (an app error: Rusp::CliReport)
    out = IO.popen(prog + ["routes"], err: [:child, :out], &:read).to_s
    st = $?
    print out
    exit(st.exitstatus || 1) unless st.success?
    File.write(kept, "#{stamp}\n#{out}") unless stamp.empty?
  end

  def self.routes_command(args)
    ENV["RUSP_ENV"] ||= "development" # (as `rusp server`: the same program, whose sources it writes or reuses)
    grep = ""
    ctrl = ""
    expanded = false
    unused = false
    i = 0
    while i < args.size
      a = args[i].to_s
      v = args[i + 1].to_s
      if a == "-g" || a == "--grep"
        grep = v
        i += 2
      elsif a.start_with?("--grep=")
        grep = a.delete_prefix("--grep=")
        i += 1
      elsif a == "-c" || a == "--controller"
        ctrl = v
        i += 2
      elsif a.start_with?("--controller=")
        ctrl = a.delete_prefix("--controller=")
        i += 1
      elsif a == "-E" || a == "--expanded"
        expanded = true
        i += 1
      elsif a == "-u" || a == "--unused"
        unused = true
        i += 1
      else
        die("rusp routes: unknown option #{a}\nusage: rusp routes [-g PATTERN] [-c CONTROLLER] [-E] [-u]")
      end
    end
    return routes_table if grep.empty? && ctrl.empty? && !expanded && !unused
    prog = dev_program("app") # Fluxpinel, or a compiled binary (rusp.rb)
    rows = [["", "", "", ""]].first(0) # [prefix, verb, path, target]: the app's table, header left out
    capture(prog + ["routes"]).each_line do |l|
      m = l.chomp.match(/\A\s*(?:([a-z_]\w*)\s+)?([A-Z][A-Z|,]*)\s+(\S+)\s+(.+?)\s*\z/)
      rows << [m[1].to_s, m[2].to_s, m[3].to_s, m[4].to_s] if m
    end
    unless grep.empty?
      g = grep.downcase
      rows = rows.select { |r| (r[0] + " " + r[1] + " " + r[2] + " " + r[3]).downcase.include?(g) }
    end
    unless ctrl.empty?
      c = underscore(ctrl.gsub("::", "/")).delete_suffix("_controller")
      rows = rows.select { |r| r[3].start_with?(c + "#") }
    end
    rows = rows.select { |r| route_unused?(r[3]) } if unused
    if rows.empty?
      say unused ? "No unused routes." : "No routes match."
      return
    end
    if unused
      say "Found #{rows.size} unused route#{rows.size == 1 ? "" : "s"}:\n\n"
    end
    if expanded
      rows.each_with_index do |r, n|
        say "--[ Route #{n + 1} ]#{"-" * 30}"
        say "Prefix            | #{r[0]}"
        say "Verb              | #{r[1]}"
        say "URI               | #{r[2]}"
        say "Controller#Action | #{r[3]}"
      end
      return
    end
    route_sheet(rows) # cli/ui.rb
  end

  # A route to controller#action whose controller has no such method and
  # no template for it (Rusp's own routes and redirects are left out).
  #: (String) -> bool
  def self.route_unused?(target)
    return false if target.start_with?("redirect(") || target.start_with?("rusp/") || !target.include?("#")
    c = target.split("#")[0].to_s
    action = target.split("#")[1].to_s.split(" ")[0].to_s
    return false if Dir.glob("app/views/#{c}/#{action}.*").size > 0
    file = "app/controllers/#{c}_controller.rb"
    return true unless File.exist?(file)
    !File.read(file).match?(/^\s*def\s+#{action}\b/)
  end

  # ---- runner and dbconsole options ---------------------------------------------

  # rusp runner [-e ENV] CODE | FILE | - : -e sets RUSP_ENV, "-" reads the
  # code from standard input.
  #: (Array[String]) -> Array[String]
  def self.runner_options(args)
    out = [""].first(0)
    i = 0
    while i < args.size
      a = args[i].to_s
      if out.empty? && (a == "-e" || a == "--environment")
        ENV["RUSP_ENV"] = args[i + 1].to_s
        i += 2
        next
      elsif out.empty? && a.start_with?("--environment=")
        ENV["RUSP_ENV"] = a.delete_prefix("--environment=")
      elsif out.empty? && (a == "-w" || a == "--skip-executor")
        nil
      elsif out.empty? && a == "-"
        mkdir_p(gen_dir)
        File.write("#{gen_dir}/runner_stdin.rb", $stdin.read.to_s)
        out << "#{gen_dir}/runner_stdin.rb"
      else
        out << a
      end
      i += 1
    end
    out
  end

  # rusp dbconsole [-e ENV] [--mode MODE] [--header]: -e sets RUSP_ENV;
  # --mode and --header become sqlite3's own -MODE and -header.
  #: (Array[String]) -> Array[String]
  def self.dbconsole_options(args)
    out = [""].first(0)
    i = 0
    while i < args.size
      a = args[i].to_s
      v = args[i + 1].to_s
      if a == "-e" || a == "--environment"
        ENV["RUSP_ENV"] = v
        i += 1
      elsif a.start_with?("--environment=")
        ENV["RUSP_ENV"] = a.delete_prefix("--environment=")
      elsif a == "--mode"
        out << "-" + v
        i += 1
      elsif a.start_with?("--mode=")
        out << "-" + a.delete_prefix("--mode=")
      elsif a == "--header"
        out << "-header"
      elsif a == "--no-header"
        out << "-noheader"
      elsif a == "-p" || a == "--include-password"
        status("note", "#{a}: psql and mysql read the password from PGPASSWORD / MYSQL_PWD")
      elsif a == "--db" || a == "--database"
        status("note", "#{a}: the console opens the environment's database (DATABASE_URL picks another)")
        i += 1
      else
        out << a
      end
      i += 1
    end
    out
  end

  # ---- db -------------------------------------------------------------------------

  # Several db: tasks in a row on one build (stops at the first that fails).
  #: (Array[String]) -> void
  def self.cmd_db_steps(tasks)
    prog = dev_program("db") # (the db: tasks' sources: no gems, cli/rusp.rb build)
    ENV["RUSP_CLI_REPORT"] = "1" # (an app error: Rusp::CliReport)
    tasks.each { |t| exit(1) unless system(*(prog + [t])) }
  end

  # rusp db:system:change --to=postgresql|mysql|sqlite3: the adapter gem of
  # the Gemfile and config/database.yml.
  #: (Array[String]) -> void
  def self.cmd_db_system_change(args)
    to = ""
    args.each_with_index do |a, i|
      to = a.delete_prefix("--to=") if a.start_with?("--to=")
      to = args[i + 1].to_s if a == "--to"
    end
    die("usage: rusp db:system:change --to=postgresql|mysql|sqlite3") if to.empty?
    need_app!
    to = "mysql" if to.start_with?("mariadb")
    family = %w[sqlite sqlite3].include?(to) ? "sqlite3" : db_adapter_family(to)
    die("rusp db:system:change: --to=#{to}: postgresql, mysql or sqlite3") if family == "sqlite3" && !%w[sqlite sqlite3].include?(to)
    gem_name = gems_adapter_gem(family)
    old = %w[rusp_sqlite rusp_pg rusp_mysql sqlite3 pg mysql2 trilogy]
    src = File.exist?("Gemfile") ? File.read("Gemfile") : ""
    done = false
    lines = src.lines.map do |l|
      m = l.match(/\A\s*gem\s+["']([\w-]+)["']/)
      if m && old.include?(m[1].to_s)
        if done
          ""
        else
          done = true
          "gem \"#{gem_name}\"\n"
        end
      else
        l
      end
    end
    body = lines.join
    body = body + (body.empty? || body.end_with?("\n") ? "" : "\n") + "gem \"#{gem_name}\"\n" unless done
    if body != src
      File.write("Gemfile", body)
      status("update", "Gemfile (gem \"#{gem_name}\")")
    end
    yml = family == "sqlite3" ? CONFIG_YML_DATABASE : gems_database_yml(family, app_name)
    if !File.exist?("config/database.yml") || File.read("config/database.yml") != yml
      mkdir_p("config")
      File.write("config/database.yml", yml)
      status("update", "config/database.yml (#{family})")
    end
  end

  # ---- about, notes, stats ---------------------------------------------------------

  #: () -> void
  def self.cmd_about
    rows = [["", ""]].first(0)
    rows << ["Rusp version", RUSP_VERSION]
    have = spinel_revision
    rows << ["Spinel revision", "#{have.empty? ? "(not found: #{spinel_bin})" : have[0, 12]} (verified with #{pinned_spinel[0, 12]})"]
    cc = capture(["cc", "--version"]).lines.first.to_s.strip
    rows << ["C compiler", cc.empty? ? "(not found)" : cc]
    env = ENV["RUSP_ENV"].to_s
    rows << ["Environment", env.empty? ? "development" : env]
    if File.exist?("config/routes.rb")
      rows << ["Application root", Dir.pwd]
      rows << ["Database adapter", about_database(env.empty? ? "development" : env)]
      last = Dir.glob("db/migrate/*.rb").map { |f| File.basename(f).split("_").first.to_s }.max.to_s
      rows << ["Latest migration", last.empty? ? "(none)" : last]
      names = gems_gemfile_names(Dir.pwd)
      rows << ["Gems", names.empty? ? "(none)" : names.join(", ")]
    end
    say "About your application's environment"
    rows.each { |r| say r[0].ljust(26) + r[1] }
  end

  # The adapter and database of an environment, as rusp dbconsole finds them.
  #: (String) -> String
  def self.about_database(env)
    url = ENV["DATABASE_URL"].to_s
    adapter = "sqlite3"
    database = ENV["DATABASE_PATH"].to_s
    if url.empty? && File.exist?("config/database.yml")
      data = yml_read("config/database.yml")
      cfg = data.is_a?(Hash) ? data[env] : nil
      if cfg.is_a?(Hash)
        adapter = db_adapter_family(cfg["adapter"].to_s)
        database = cfg["database"].to_s if database.empty?
      end
    end
    adapter = "postgresql" if url.start_with?("postgres")
    adapter = "mysql2" if url.start_with?("mysql")
    database = "db/#{env}.sqlite3" if database.empty? && adapter == "sqlite3"
    url.empty? ? "#{adapter} (#{database})" : "#{adapter} (DATABASE_URL)"
  end

  NOTES_DIRS = %w[app config db lib test]
  NOTES_EXTS = %w[.rb .rake .erb .yml .yaml .js .ts .css .scss .builder]

  # rusp notes [-a TAG...]: FIXME, OPTIMIZE and TODO comments of app,
  # config, db, lib and test, by file.
  #: (Array[String]) -> void
  def self.cmd_notes(args)
    tags = [""].first(0)
    i = 0
    while i < args.size
      a = args[i].to_s
      if a == "-a" || a == "--annotations"
        i += 1
        while i < args.size && !args[i].to_s.start_with?("-")
          tags << args[i].to_s
          i += 1
        end
        next
      elsif a.start_with?("--annotations=")
        a.delete_prefix("--annotations=").split(",").each { |t| tags << t }
      else
        die("rusp notes: unknown option #{a} (rusp notes [-a TAG...])")
      end
      i += 1
    end
    tags = %w[FIXME OPTIMIZE TODO] if tags.empty?
    found = [["", "", "", ""]].first(0) # [file, line, tag, text]
    files = [""].first(0)
    NOTES_DIRS.each { |d| Dir.glob("#{d}/**/*").sort.each { |f| files << f if File.file?(f) && NOTES_EXTS.include?(File.extname(f)) } }
    files.each do |f|
      ext = File.extname(f)
      n = 0
      File.read(f).each_line do |raw|
        n += 1
        note = notes_in_line(raw.chomp, ext, tags)
        found << [f, n.to_s, note[0].to_s, note[1].to_s] unless note[0].to_s.empty?
      end
    end
    return if found.empty?
    w = found.map { |x| x[1].length }.max.to_i
    file = ""
    found.each do |x|
      if x[0] != file
        say "" unless file.empty?
        file = x[0]
        say "#{file}:"
      end
      say "  * [#{x[1].rjust(w)}] [#{x[2]}] #{x[3]}"
    end
    say ""
  end

  # [tag, text] of a comment line that starts with one of tags (["", ""] if none).
  #: (String, String, Array[String]) -> Array[String]
  def self.notes_in_line(line, ext, tags)
    markers = case ext
              when ".erb" then ["<%#", "#"]
              when ".js", ".ts", ".css", ".scss" then ["//", "/*"]
              else ["#"]
              end
    markers.each do |mk|
      at = line.index(mk)
      next if at.nil?
      after = line[(at + mk.length)..].to_s.strip
      tags.each do |t|
        next unless after.start_with?(t)
        tail = after[t.length..].to_s
        next if tail.match?(/\A\w/)
        text = tail.sub(/\A[\s:]+/, "").sub(/\s*(%>|\*\/)\s*\z/, "").strip
        return [t, text]
      end
    end
    ["", ""]
  end

  # [name, folder] rows of rusp stats, code first, then tests.
  STATS_DIRS = [["Controllers", "app/controllers"], ["Helpers", "app/helpers"], ["Jobs", "app/jobs"], ["Models", "app/models"],
                ["Mailers", "app/mailers"], ["Mailboxes", "app/mailboxes"], ["Channels", "app/channels"], ["Views", "app/views"],
                ["JavaScript", "app/javascript"], ["Policies", "app/policies"], ["Components", "app/components"], ["Live components", "app/live"],
                ["Notifications", "app/notifications"], ["Listeners", "app/listeners"], ["Middleware", "app/middleware"],
                ["Resources", "app/resources"], ["Validators", "app/validators"], ["Admin", "app/admin"], ["Libraries", "lib"],
                ["Controller tests", "test/controllers"], ["Helper tests", "test/helpers"], ["Model tests", "test/models"],
                ["Mailer tests", "test/mailers"], ["Mailbox tests", "test/mailboxes"], ["Channel tests", "test/channels"],
                ["Job tests", "test/jobs"], ["Policy tests", "test/policies"], ["Integration tests", "test/integration"],
                ["System tests", "test/system"]]

  STATS_EXTS = %w[.rb .rake .erb .js .ts .jsx .tsx]

  # rusp stats: lines, lines of code, classes and methods per folder.
  #: () -> void
  def self.cmd_stats
    rows = [[""]].first(0) # [name, lines, loc, classes, methods, test?]
    STATS_DIRS.each do |d|
      files = Dir.glob("#{d[1]}/**/*").sort.select { |f| File.file?(f) && STATS_EXTS.include?(File.extname(f)) }
      next if files.empty?
      t = [0, 0, 0, 0]
      files.each do |f|
        c = stats_count(f)
        4.times { |k| t[k] = t[k].to_i + c[k].to_i }
      end
      rows << [d[0].to_s, t[0].to_s, t[1].to_s, t[2].to_s, t[3].to_s, d[1].to_s.start_with?("test/") ? "1" : ""]
    end
    sep = "+----------------------+--------+--------+---------+---------+-----+-------+"
    say sep
    say "| Name                 |  Lines |    LOC | Classes | Methods | M/C | LOC/M |"
    say sep
    tot = [0, 0, 0, 0]
    code = 0
    tests = 0
    rows.each do |r|
      say stats_row(r[0].to_s, r[1].to_i, r[2].to_i, r[3].to_i, r[4].to_i)
      4.times { |k| tot[k] = tot[k].to_i + r[k + 1].to_i }
      if r[5].to_s.empty?
        code += r[2].to_i
      else
        tests += r[2].to_i
      end
    end
    say sep
    say stats_row("Total", tot[0].to_i, tot[1].to_i, tot[2].to_i, tot[3].to_i)
    say sep
    ratio = code == 0 ? "0.0" : (tests.to_f / code).round(1).to_s
    say "  Code LOC: #{code}     Test LOC: #{tests}     Code to Test Ratio: 1:#{ratio}"
  end

  #: (String, Integer, Integer, Integer, Integer) -> String
  def self.stats_row(name, lines, loc, classes, methods)
    mc = classes == 0 ? 0 : methods / classes
    locm = methods == 0 ? 0 : loc / methods - 2
    locm = 0 if locm < 0
    "| #{name.ljust(20)} | #{lines.to_s.rjust(6)} | #{loc.to_s.rjust(6)} | #{classes.to_s.rjust(7)} | #{methods.to_s.rjust(7)} | #{mc.to_s.rjust(3)} | #{locm.to_s.rjust(5)} |"
  end

  # [lines, code lines, classes, methods] of one file.
  #: (String) -> Array[Integer]
  def self.stats_count(f)
    ext = File.extname(f)
    ruby = ext == ".rb" || ext == ".rake"
    js = ext == ".js" || ext == ".ts" || ext == ".jsx" || ext == ".tsx"
    lines = 0
    loc = 0
    classes = 0
    methods = 0
    block = false
    File.read(f).each_line do |raw|
      lines += 1
      s = raw.strip
      if ruby
        block = true if s.start_with?("=begin")
        if block
          block = false if s.start_with?("=end")
          next
        end
        classes += 1 if s.match?(/\A(class|module)\s+[_A-Z]/)
        methods += 1 if s.match?(/\Adef\s+[_a-z]/) || s.match?(/\Adef\s+self\./)
        loc += 1 unless s.empty? || s.start_with?("#")
      elsif js
        if block
          block = false if s.include?("*/")
          next
        end
        if s.start_with?("/*")
          block = !s.include?("*/")
          next
        end
        classes += 1 if s.match?(/\A(export\s+(default\s+)?)?class\b/)
        methods += 1 if s.match?(/function\b/) || s.match?(/\A(async\s+)?[a-zA-Z_]\w*\s*\([^)]*\)\s*\{/) && !s.match?(/\A(if|for|while|switch|catch)\b/)
        loc += 1 unless s.empty? || s.start_with?("//")
      else
        loc += 1 unless s.empty? || s.start_with?("<%#")
      end
    end
    [lines, loc, classes, methods]
  end

  # ---- log, tmp, middleware, initializers, time zones, boot -------------------------

  # rusp log:clear: truncates log/*.log (LOGS=development,test for some).
  #: () -> void
  def self.cmd_log_clear
    only = ENV["LOGS"].to_s
    files = Dir.glob("log/*.log").sort
    unless only.empty? || only == "all"
      want = only.split(",").map { |x| "log/#{x.strip}.log" }
      files = files.select { |f| want.include?(f) }
    end
    if files.empty?
      say "No log files in log/."
      return
    end
    files.each do |f|
      File.write(f, "")
      status("truncate", "#{f}")
    end
  end

  # rusp tmp:clear: empties tmp/cache, tmp/sockets, tmp/screenshots and
  # tmp/storage (tmp/pids and tmp/maintenance.json stay).
  #: () -> void
  def self.cmd_tmp_clear
    n = 0
    %w[tmp/cache tmp/sockets tmp/screenshots tmp/storage].each do |d|
      next unless File.directory?(d) && !File.symlink?(d)
      Dir.children(d).sort.each do |c|
        rm_tree(File.join(d, c))
        n += 1
      end
      status("clear", "#{d}/")
    end
    say "Nothing to clear in tmp/." if n == 0
  end

  # Deletes a file or a folder and everything in it (links themselves, not
  # what they point to).
  #: (String) -> void
  def self.rm_tree(path)
    if File.directory?(path) && !File.symlink?(path)
      Dir.children(path).each { |c| rm_tree(File.join(path, c)) }
      Dir.rmdir(path)
    else
      File.delete(path)
    end
  end

  # rusp middleware: the app's middleware (Rusp.use) in the order requests
  # pass them, then the routes.
  #: () -> void
  def self.cmd_middleware
    need_app!
    found = [["", ""]].first(0)
    ([app_config_file] + Dir.glob("config/initializers/*.rb").sort).each do |f|
      next unless File.exist?(f)
      n = 0
      File.read(f).each_line do |l|
        n += 1
        m = l.match(/\A\s*Rusp\.use[\s(]+(.+?)\)?\s*\z/)
        found << [m[1].to_s, "#{f}:#{n}"] if m
      end
    end
    found.each { |x| say "use #{x[0]}   # #{x[1]}" }
    say "run the app's routes   # config/routes.rb"
    say "(Rusp.use NAME.new adds one; rusp generate middleware NAME writes it)" if found.empty?
  end

  # rusp initializers: config/initializers/*.rb in the order the build
  # loads them (after config/application.rb).
  #: () -> void
  def self.cmd_initializers
    need_app!
    say app_config_file
    Dir.glob("config/environments/*.rb").sort.each { |f| say "#{f}   # when RUSP_ENV=#{File.basename(f, ".rb")}" }
    Dir.glob("config/initializers/*.rb").sort.each { |f| say f }
  end

  # rusp time:zones [CC]: the zone names config.time_zone (and TZ) take,
  # from the system's zone table; CC filters by country (US, FR...).
  # time:zones:local prints this machine's zone.
  #: (String, String) -> void
  def self.cmd_time_zones(cmd, filter)
    if cmd == "time:zones:local"
      tz = ENV["TZ"].to_s
      if tz.empty? && File.symlink?("/etc/localtime")
        link = File.readlink("/etc/localtime")
        tz = link.include?("zoneinfo/") ? link.split("zoneinfo/").last.to_s : link
      end
      say tz.empty? ? "UTC" : tz
      return
    end
    cc = cmd == "time:zones:us" ? "US" : filter.upcase
    die("rusp time:zones: filter by a two-letter country code (rusp time:zones US)") unless cc.empty? || cc.match?(/\A[A-Z]{2}\z/)
    tab = ["/usr/share/zoneinfo/zone1970.tab", "/usr/share/zoneinfo/zone.tab"].find { |f| File.exist?(f) }.to_s
    die("no zone table (/usr/share/zoneinfo/zone.tab): install the system's tzdata") if tab.empty?
    rows = [["", "", ""]].first(0)
    File.read(tab).each_line do |l|
      next if l.start_with?("#") || l.strip.empty?
      cols = l.chomp.split("\t")
      codes = cols[0].to_s.split(",")
      next unless cc.empty? || codes.include?(cc)
      rows << [cols[2].to_s, cols[0].to_s, cols[3].to_s]
    end
    rows = rows.sort_by { |r| r[0] }
    say "UTC" if cc.empty?
    w = rows.map { |r| r[0].length }.max.to_i
    rows.each { |r| say "#{r[0].ljust(w)}  #{r[1]}#{r[2].empty? ? "" : "  " + r[2]}" }
  end

  # rusp boot [-e ENV]: builds the app and boots it (routes, controllers,
  # callbacks, config) without serving.
  #: (Array[String]) -> void
  def self.cmd_boot(args)
    args.each_with_index do |a, i|
      ENV["RUSP_ENV"] = args[i + 1].to_s if a == "-e" || a == "--environment"
    end
    prog = dev_program("app")
    exit(1) unless system(*(prog + ["--check"]))
    env = ENV["RUSP_ENV"].to_s
    say "booted (#{env.empty? ? "development" : env})"
  end

  # ---- help ------------------------------------------------------------------------

  COMMAND_HELP = {
    "about" => "rusp about\n\nRusp's version, the Spinel revision, the C compiler, the environment, and the app's\nroot, database adapter, latest migration and gems.",
    "notes" => "rusp notes [-a TAG...]\n\nLists the FIXME, OPTIMIZE and TODO comments (or the TAGs given) of app/, config/,\ndb/, lib/ and test/, by file and line.",
    "stats" => "rusp stats\n\nLines, lines of code, classes and methods of each folder of the app and its tests,\nand the code to test ratio.",
    "secret" => "rusp secret\n\nPrints a random 128-character hex secret (for SECRET_KEY_BASE or secret_key_base).",
    "log:clear" => "rusp log:clear\n\nTruncates log/*.log (LOGS=development,test truncates only those).",
    "tmp:clear" => "rusp tmp:clear\n\nEmpties tmp/cache, tmp/sockets, tmp/screenshots and tmp/storage.",
    "middleware" => "rusp middleware\n\nThe app's middleware (Rusp.use lines of config/application.rb and\nconfig/initializers) in the order requests pass them.",
    "initializers" => "rusp initializers\n\nThe configuration files in the order the build loads them: config/application.rb,\nconfig/environments/<env>.rb (the one RUSP_ENV picks), config/initializers/*.rb.",
    "time:zones" => "rusp time:zones [CC] | time:zones:all | time:zones:us | time:zones:local\n\nThe zone names config.time_zone (and TZ) take, from the system's zone table;\nCC filters by country code (also time:zones[US]). time:zones:local: this machine's zone.",
    "boot" => "rusp boot [-e ENV]\n\nBuilds the app and boots it without serving: routes, controllers, callbacks and\nconfiguration resolve, or it fails with the error.",
    "unused_routes" => "rusp unused_routes [-g PATTERN] [-c CONTROLLER]   (also: rusp routes -u)\n\nRoutes whose controller has no such action method and no template for it.",
    "test:system" => "rusp test:system\n\nRuns the tests in test/system (rusp test runs every test, system tests included).",
    "test:all" => "rusp test:all\n\nRuns every test: the same as rusp test.",
    "test:db" => "rusp test:db\n\nRuns every test on a fresh database: the same as rusp test, which always builds one.",
    "test:units" => "rusp test:units\n\nRuns the tests in test/models, test/helpers and test/unit.",
    "test:functionals" => "rusp test:functionals\n\nRuns the tests in test/controllers, test/mailers and test/functional.",
    "db:migrate:reset" => "rusp db:migrate:reset\n\nDrops the database, creates it again and applies every migration (no seeds).",
    "db:seed:replant" => "rusp db:seed:replant\n\nEmpties the database and runs db/seeds.rb again: the same as rusp db:reset.",
    "db:system:change" => "rusp db:system:change --to=postgresql|mysql|sqlite3\n\nSwitches the app's database: the adapter gem of the Gemfile and config/database.yml.",
    "db:create" => "rusp db:create\n\nCreates the PostgreSQL or MySQL database of RUSP_ENV (a SQLite file is created on first use).",
    "db:drop" => "rusp db:drop\n\nDrops the database of RUSP_ENV (deletes the SQLite file).",
    "db:version" => "rusp db:version\n\nPrints the current schema version.",
    "db:prepare" => "rusp db:prepare\n\nCreates the database if needed and applies pending migrations (db:setup for a new one).",
    "db:setup" => "rusp db:setup\n\nCreates the database, loads the schema and runs db/seeds.rb.",
    "db:schema:load" => "rusp db:schema:load\n\nLoads the db/schema.rb compiled into this build.",
    "db:schema:dump" => "rusp db:schema:dump\n\nWrites db/schema.rb and db/schema.sql from the database.",
    "db:structure:dump" => "rusp db:structure:dump\n\nWrites db/structure.sql from the database.",
    "db:migrate:status" => "rusp db:migrate:status\n\nLists migrations, up or down (also rusp db:status).",
    "db:migrate:redo" => "rusp db:migrate:redo [STEP=n]\n\nRolls back the last n migrations (default 1) and applies them again.",
    "db:migrate:up" => "rusp db:migrate:up VERSION=x\n\nApplies one migration.",
    "db:migrate:down" => "rusp db:migrate:down VERSION=x\n\nUndoes one migration.",
    "credentials:fetch" => "rusp credentials:fetch PATH [-e ENV]\n\nPrints one value of the decrypted credentials (aws.access_key_id for a nested key).",
    "credentials:keys" => "rusp credentials:keys [-e ENV]\n\nLists the paths of the keys in the decrypted credentials.",
    "credentials:diff" => "rusp credentials:diff --enroll | --disenroll | PATH\n\n--enroll adds the credentials files to .gitattributes (diff=rails_credentials), and\nrusp credentials:edit then sets up the git diff driver, so `git diff` shows them\ndecrypted; --disenroll takes them out. With PATH, prints the file decrypted (what git runs).",
    "help" => "rusp help [COMMAND]   (also: rusp COMMAND --help, -h)\n\nThe list of commands, or one command's details."
  }

  # rusp help COMMAND for the commands of this file, and the pointer of
  # the others ("" for none).
  #: (String) -> String
  def self.command_help(cmd)
    base = cmd.sub(/\[.*\]\z/, "")
    text = COMMAND_HELP[base]
    return text.to_s unless text.nil?
    return COMMAND_HELP["time:zones"].to_s if base.start_with?("time:zones")
    if base.start_with?("test:")
      dirs = test_folders(base)
      return "rusp #{base}\n\nRuns the tests in #{dirs.join(", ")} (rusp test #{dirs.join(" ")})."
    end
    line = pointer_line(base)
    line.empty? ? "" : "rusp #{base}: #{line}"
  end
end
