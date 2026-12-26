# config/environments/*.rb: one file per environment (development.rb,
# test.rb, production.rb, and any other: staging.rb), all compiled into
# the binary; the one RUSP_ENV names runs at boot, before Rusp loads
# (see lib/rusp/support/environment.rb).
$rusp_cli_yaml_code = nil

module RuspCLI
  # Settings a config file may set (Rusp::Configuration's writers); any
  # other `config.x` line is commented out by the build, with a warning.
  CONFIG_SETTINGS = %w[log_level log_format log_requests log_sql show_exceptions consider_all_requests_local hosts
                       force_ssl assume_ssl trust_proxy proxy_hops cache_store asset_host port bind workers threads
                       time_zone database_path database_url migrate_on_boot session_secure session_expire_after
                       security_headers jobs_inline cable_origins set
                       action_mailer.delivery_method action_mailer.smtp_settings action_mailer.default_url_options
                       action_mailer.show_previews active_storage.service active_storage.root public_file_server.headers]

  # The `config.x` / `config.x.y` a line sets, or "" when it sets none.
  #: (String) -> String
  def self.config_setting(line)
    m = line.match(/\A\s*(?:Rails\.application\.|Rusp::Application\.)?config\.([a-z_]+)(\.([a-z_]+))?/)
    return "" if m.nil?
    one = m[1].to_s
    two = m[3].to_s
    return one if two.empty? || CONFIG_SETTINGS.include?(one)
    one + "." + two
  end

  # Brackets, do/end and if/unless/case/begin/def... blocks opened minus
  # closed on a line (strings skipped).
  #: (String) -> Integer
  def self.config_depth(line)
    code = line.gsub(/"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'/, "\"\"").sub(/\s#.*\z/, "")
    d = code.count("([{") - code.count(")]}")
    d += 1 if code.match?(/\bdo(\s*\|[^|]*\|)?\s*\z/)
    d += 1 if code.match?(/\A\s*(if|unless|while|until|case|begin|def|class|module)\b/) && !code.match?(/\bend\s*\z/)
    d -= 1 if code.strip == "end"
    d
  end

  # The last line of the statement that starts at lines[i]: open brackets
  # and blocks, a trailing `\`, `,` or operator, and next lines that go on
  # with `.method` / `&.method` all belong to it.
  #: (Array[String], Integer) -> Integer
  def self.config_statement_end(lines, i)
    j = i
    depth = config_depth(lines[i].to_s)
    while j + 1 < lines.size
      cur = lines[j].to_s.sub(/\s#.*\z/, "").rstrip
      nxt = lines[j + 1].to_s.strip
      go_on = depth > 0 || cur.end_with?("\\") || cur.match?(/(,|&&|\|\||\+|=)\z/) || nxt.start_with?(".") || nxt.start_with?("&.")
      break unless go_on
      j += 1
      depth += config_depth(lines[j].to_s)
    end
    j
  end

  # 1.year, 30.days, 5.minutes in a setting -> the seconds (config files
  # run before Rusp and its core extensions load).
  DURATION_SECONDS = { "second" => 1, "minute" => 60, "hour" => 3600, "day" => 86_400, "week" => 604_800,
                       "month" => 2_629_746, "year" => 31_556_952 }

  #: (String) -> String
  def self.config_durations(stmt)
    stmt.gsub(/\b(\d+)\.(second|minute|hour|day|week|month|year)s?\b(\.to_i)?/) do |m|
      md = m.match(/(\d+)\.(second|minute|hour|day|week|month|year)/)
      (md[1].to_i * DURATION_SECONDS[md[2].to_s].to_i).to_s
    end
  end

  # A config file as Rusp builds it, line for line (file:line stays
  # right): `require` lines (boot, the framework, the bundle) and
  # `Rails.application.configure do` become what Rusp reads; settings
  # Rusp has no knob for are commented out and named in one warning.
  # Answers [the filtered source, the supported config statements].
  #: (String, String) -> Array[String]
  def self.config_filter(src, file)
    out = +""
    moved = +""
    ignored = [""]
    ignored.pop
    lines = src.lines
    i = 0
    while i < lines.size
      line = lines[i].to_s
      if line.match?(/\A\s*(require|require_relative)\s*\(?\s*["'](boot|rails|rails\/[\w\/]+|active_\w+(\/[\w\/]+)?|action_\w+(\/[\w\/]+)?|bundler\/setup)["']/) ||
         line.match?(/\A\s*Bundler\.require\b/)
        out << "# (rusp build) " << line.lstrip
        i += 1
        next
      end
      if line.match?(/\A\s*Rails\.application\.configure\s+do\s*\z/)
        out << line.sub("Rails.application.configure do", "Rusp.configure do |config|")
        i += 1
        next
      end
      key = config_setting(line)
      if key.empty?
        out << line
        i += 1
        next
      end
      # the whole statement (a hash or block over several lines, a chain)
      j = config_statement_end(lines, i)
      stmt = +""
      (i..j).each { |k| stmt << lines[k].to_s }
      if CONFIG_SETTINGS.include?(key)
        stmt = config_durations(stmt)
        s = stmt.gsub(/\A(\s*)(?:Rails\.application\.|Rusp::Application\.)config\./) { |m| m[/\A\s*/].to_s + "config." }
        moved << s
        out << stmt
      else
        ignored << "config.#{key} (#{file}:#{i + 1})"
        stmt.each_line { |l| out << "# (not used by Rusp) " << l.lstrip }
      end
      i = j + 1
    end
    unless ignored.empty?
      $stderr.puts "rusp: #{file}: settings Rusp does not use, commented out in the build: #{ignored.map { |x| x.split(" (").first }.uniq.join(", ")}"
    end
    [out, moved]
  end

  # build/environments.rb, loaded before Rusp: storage.yml's services,
  # config/application.rb's settings, then the environment's own file
  # (Rusp.configure, or the `Rails.application.configure do` form). False
  # when the app has none of them.
  #: () -> bool
  def self.compile_environments
    files = Dir.glob("config/environments/*.rb").sort
    app = File.exist?("config/application.rb")
    storage = storage_yml_code
    return false if files.empty? && !app && storage.empty?
    mkdir_p("build/environments")
    code = +"# Generated by `rusp build` from config/. Do not edit.\n"
    code << storage
    if app
      r = config_filter(File.read("config/application.rb"), "config/application.rb")
      moved = r[1].to_s
      unless moved.empty?
        code << "Rusp::Application.configure do |config|\n" << moved << "end\n"
      end
      # what runs after Rusp has loaded: the file without its settings
      body = +""
      r[0].to_s.each_line do |l|
        body << (config_setting(l).empty? || l.lstrip.start_with?("#") ? l : "# (moved to the boot prelude) " + l.lstrip)
      end
      File.write("build/application.rb", config_strip_moved(body))
    end
    code << "case Rusp.env.name\n" unless files.empty?
    files.each do |f|
      dest = File.join("build/environments", File.basename(f))
      File.write(dest, config_filter(File.read(f), f)[0].to_s)
      code << "when #{File.basename(f, ".rb").dump}\n"
      code << "  require_relative #{File.expand_path(dest).dump}\n"
    end
    code << "end\n" unless files.empty?
    File.write("build/environments.rb", code)
    true
  end

  # The moved settings' continuation lines (a hash over several lines)
  # left in build/application.rb, commented out too.
  #: (String) -> String
  def self.config_strip_moved(body)
    out = +""
    depth = 0
    body.each_line do |l|
      if depth > 0
        depth += config_depth(l)
        out << "# " << l.lstrip
        next
      end
      out << l
      depth = config_depth(l.sub("# (moved to the boot prelude) ", "")) if l.start_with?("# (moved to the boot prelude) ")
      depth = 0 if depth < 0
    end
    out
  end

  # config/initializers/*.rb as the build compiles them (after Rusp and
  # config/application.rb load): `Rails.application.config.x` lines Rusp
  # has a knob for become Rusp::Application.config.x; the rest are
  # commented out with a warning. Answers the manifest lines.
  #: (String) -> String
  def self.compile_initializers(root)
    files = Dir.glob("config/initializers/*.rb").sort
    return "" if files.empty?
    mkdir_p("build/initializers")
    m = +""
    files.each do |f|
      src = config_filter(File.read(f), f)[0].to_s.gsub(/^(\s*)Rails\.application\.config\./) { |x| x[/\A\s*/].to_s + "Rusp::Application.config." }
      dest = File.join("build/initializers", File.basename(f))
      File.write(dest, src)
      m << "require_relative #{File.join(root, dest).dump}\n"
    end
    m
  end

  # ---- config/*.yml ----------------------------------------------------------------

  #: (String) -> untyped
  def self.yml_read(path)
    src = File.read(path)
    src = db_erb_env(src, /<%=\s*ENV\.fetch\(\s*["']([A-Za-z0-9_]+)["']\s*\)\s*\{\s*["']?([^"'}]*)["']?\s*\}\s*%>/)
    src = db_erb_env(src, /<%=\s*ENV\.fetch\(\s*["']([A-Za-z0-9_]+)["']\s*,\s*["']?([^"')]*)["']?\s*\)\s*%>/)
    src = db_erb_env(src, /<%=\s*ENV\[\s*["']([A-Za-z0-9_]+)["']\s*\]\s*(?:\|\|\s*["']([^"']*)["']\s*)?%>/)
    src = src.gsub(/<%=\s*Rails\.root\.join\(\s*["']([^"']+)["']\s*\)\s*%>/) { |m| m[/["']([^"']+)["']/, 1].to_s }
    src = src.gsub(/<%.*?%>/m, "")
    begin
      YAML.load(src, aliases: true)
    rescue StandardError => e
      die("#{path}: #{e.message}")
    end
  end

  # config/storage.yml: each named service (`local: { service: Disk, root: storage }`,
  # `amazon: { service: S3, bucket: ..., region: ... }`) as a Rusp.storage_yml
  # line, which `config.active_storage.service = :amazon` then selects.
  STORAGE_KEYS = { "Disk" => [["root", "RUSP_STORAGE_PATH"]],
                   "S3" => [["bucket", "S3_BUCKET"], ["region", "S3_REGION"], ["access_key_id", "S3_ACCESS_KEY_ID"],
                            ["secret_access_key", "S3_SECRET_ACCESS_KEY"], ["endpoint", "S3_ENDPOINT"], ["force_path_style", "S3_FORCE_PATH_STYLE"]],
                   "GCS" => [["bucket", "GCS_BUCKET"], ["credentials", "GCS_CREDENTIALS"]],
                   "AzureStorage" => [["container", "AZURE_STORAGE_CONTAINER"]] }

  #: () -> String
  def self.storage_yml_code
    return "" unless File.exist?("config/storage.yml")
    data = yml_read("config/storage.yml")
    return "" unless data.is_a?(Hash)
    code = +""
    data.each do |name, cfg|
      next unless cfg.is_a?(Hash)
      svc = cfg["service"].to_s
      kind = { "Disk" => "disk", "S3" => "s3", "GCS" => "gcs", "AzureStorage" => "azure" }[svc]
      if kind.nil?
        $stderr.puts "rusp: config/storage.yml: #{name}: service #{svc} is not one Rusp has (Disk, S3, GCS, AzureStorage); ignored"
        next
      end
      vars = [""]
      vars.pop
      vals = [""]
      vals.pop
      STORAGE_KEYS[svc].each do |k|
        v = cfg[k[0]]
        next if v.nil? || v.is_a?(Hash)
        vars << k[1]
        vals << db_config_expr(v.to_s)
      end
      code << "Rusp.storage_yml(#{name.to_s.dump}, #{kind.dump}, [#{vars.map(&:dump).join(", ")}], [#{vals.join(", ")}])\n"
    end
    code
  end

  # config/cable.yml, cache.yml and queue.yml as Rusp calls, per
  # environment (build/yaml_settings.rb, loaded with config/application.rb).
  # The same text is read by the service and integration detection, so a
  # `adapter: redis` compiles the Redis integration in.
  #: () -> String
  def self.yaml_settings_code
    cached = $rusp_cli_yaml_code
    return cached.to_s unless cached.nil?
    code = +""
    per_env = [["", ""]].first(0) # [env, line]
    if File.exist?("config/cable.yml")
      data = yml_read("config/cable.yml")
      if data.is_a?(Hash)
        data.each do |env, cfg|
          next unless cfg.is_a?(Hash)
          a = cfg["adapter"].to_s
          case a
          when "redis"
            opts = cfg["channel_prefix"].nil? ? "" : ", channel_prefix: #{cfg["channel_prefix"].to_s.dump}"
            per_env << [env.to_s, "ENV[\"RUSP_CABLE_REDIS_URL\"] = #{db_config_expr(cfg["url"].to_s)} if ENV[\"RUSP_CABLE_REDIS_URL\"].to_s.empty?"] unless cfg["url"].nil?
            per_env << [env.to_s, "Rusp.cable_adapter :redis#{opts}"]
          when "solid_cable", "postgresql", "database"
            per_env << [env.to_s, "Rusp.cable_adapter :database"]
          when "async", "test", ""
            nil
          else
            $stderr.puts "rusp: config/cable.yml: #{env}: adapter #{a} is not one Rusp has (async, redis, solid_cable); ignored"
          end
        end
      end
    end
    if File.exist?("config/cache.yml")
      data = yml_read("config/cache.yml")
      if data.is_a?(Hash)
        data.each do |env, cfg|
          next unless cfg.is_a?(Hash) && !%w[default].include?(env.to_s)
          store = cfg["store"].to_s
          store = "sqlite" if store.empty? && cfg.key?("database")
          per_env << [env.to_s, "Rusp.cache_store = :#{store}"] if %w[sqlite redis].include?(store) # (memory: the default, nothing to compile)
          ns = cfg["namespace"] || (cfg["store_options"].is_a?(Hash) ? cfg["store_options"]["namespace"] : nil)
          per_env << [env.to_s, "ENV[\"RUSP_CACHE_NAMESPACE\"] = #{ns.to_s.dump} if ENV[\"RUSP_CACHE_NAMESPACE\"].to_s.empty?"] unless ns.nil?
        end
      end
    end
    if File.exist?("config/queue.yml")
      data = yml_read("config/queue.yml")
      if data.is_a?(Hash)
        data.each do |env, cfg|
          next unless cfg.is_a?(Hash) && !%w[default].include?(env.to_s)
          per_env << [env.to_s, "Rusp.job_queue :#{cfg["adapter"]}"] if %w[redis database].include?(cfg["adapter"].to_s)
          queues = [""]
          queues.pop
          w = cfg["workers"]
          if w.is_a?(Array)
            w.each do |x|
              next unless x.is_a?(Hash)
              q = x["queues"]
              (q.is_a?(Array) ? q : q.to_s.split(",")).each { |n| queues << n.to_s.strip unless n.to_s.strip.empty? || n.to_s.strip == "*" || queues.include?(n.to_s.strip) }
            end
          end
          per_env << [env.to_s, "ENV[\"RUSP_QUEUES\"] = #{queues.join(",").dump} if ENV[\"RUSP_QUEUES\"].to_s.empty?"] unless queues.empty?
        end
      end
    end
    unless per_env.empty?
      code << "# Generated by `rusp build` from config/cable.yml, cache.yml and queue.yml. Do not edit.\n"
      code << "case Rusp.env.name\n"
      per_env.map { |e| e[0] }.uniq.each do |env|
        code << "when #{env.dump}\n"
        per_env.each { |e| code << "  " << e[1].to_s << "\n" if e[0] == env }
      end
      code << "end\n"
    end
    $rusp_cli_yaml_code = code
    code
  end

  # Text the service and integration detection also reads: the yml
  # settings code, and `Rusp.storage_service :s3` (or :gcs, :azure) when a
  # config file selects a storage.yml service of that kind.
  #: () -> String
  def self.config_detection_text
    t = +yaml_settings_code
    return t unless File.exist?("config/storage.yml")
    data = yml_read("config/storage.yml")
    return t unless data.is_a?(Hash)
    cfg = (Dir.glob("config/environments/*.rb") + Dir.glob("config/application.rb")).map { |f| File.read(f) }.join("\n")
    data.each do |name, c|
      next unless c.is_a?(Hash)
      kind = { "S3" => "s3", "GCS" => "gcs", "AzureStorage" => "azure" }[c["service"].to_s]
      next if kind.nil?
      t << "Rusp.storage_service :#{kind}\n" if cfg.match?(/active_storage\.service\s*=\s*:?["']?#{Regexp.escape(name.to_s)}\b/)
    end
    t
  end

  # Does the app use the alias names of an existing app's code (the
  # application object, the job, mailer and cable base classes; the regex
  # below lists them)?
  # Only then is rusp/support/compat (and the settings object it reopens)
  # compiled in.
  #: (String) -> bool
  def self.compat_names_used?(dir)
    Dir.glob(File.join(dir, "{app,config,lib,test,db}/**/*.rb")).each do |f|
      next if base_only_file?(f)
      return true if File.read(f).match?(/\bRails\.(application|env|root|logger)\b|\bRails::Application\b|\bActiveJob::Base\b|\bActionMailer::Base\b|\bActionCable::/)
    end
    false
  end

  # Does the build serve embedded files with more than public/'s headers:
  # a frontend's gzip copies and Cache-Control, or public_file_server
  # headers from a config file?
  #: () -> bool
  def self.asset_extras_used?
    return true if ENV["RUSP_ASSET_EXTRAS"] == "1"
    return true if File.exist?("build/assets.rb") && File.read("build/assets.rb").match?(/Rusp\.asset_(gzip|cache_control)\(/)
    (Dir.glob("config/environments/*.rb") + Dir.glob("config/application.rb") + Dir.glob("config/initializers/*.rb")).any? do |f|
      File.read(f).lines.any? { |l| !l.lstrip.start_with?("#") && l.include?("public_file_server") }
    end
  end

  # Does the program declare a single-page app route (`spa "/x"` in the
  # routes, Rusp.spa in config)?
  #: (String) -> bool
  def self.spa_used?(src)
    return true if ENV["RUSP_SPA"] == "1"
    files = Dir.glob("config/*.rb") + Dir.glob("app/**/*.rb") + [src]
    files.each do |f|
      next unless File.file?(f)
      File.read(f).each_line do |l|
        next if l.lstrip.start_with?("#")
        return true if l.match?(/(\A|[\s;{(.])spa[\s(]+["':]/)
      end
    end
    false
  end

  # The file of settings code that runs once Rusp has loaded: config/application.rb
  # (as build/application.rb) or the older config/app.rb.
  #: () -> String
  def self.app_config_file
    File.exist?("config/application.rb") ? "config/application.rb" : "config/app.rb"
  end

  ENV_DEVELOPMENT = <<~'RUBY'
    # Settings for `rusp server`, `rusp runner` and the db tasks
    # (RUSP_ENV=development). An environment variable (or .env) beats a
    # setting here; `bin/<app> config` shows where each value came from.
    Rusp.configure do |config|
      config.log_level = :info                 # :debug also logs each SQL statement's timing
      config.log_requests = true
      config.show_exceptions = true
      config.action_mailer.delivery_method = :log
      # config.action_mailer.default_url_options = { host: "localhost:3000" }   # URLs outside a request (mail from jobs); a request's own host is used otherwise
      config.active_storage.service = :local
    end
  RUBY

  ENV_TEST = <<~'RUBY'
    # Settings for `rusp test` (RUSP_ENV=test).
    Rusp.configure do |config|
      config.log_level = :warn
      config.action_mailer.delivery_method = :test
      # config.action_mailer.default_url_options = { host: "www.example.com" }   # URLs outside a request (mail from jobs); a request's own host is used otherwise
      config.active_storage.service = :test
    end
  RUBY

  ENV_PRODUCTION = <<~'RUBY'
    # Settings for the release binary (RUSP_ENV=production, also when
    # RUSP_ENV is unset). Environment variables set on the server win
    # over these, so a deploy can change one without a rebuild.
    Rusp.configure do |config|
      config.log_level = :info
      # config.log_format = :json                        # one JSON object per line (journald, Loki)
      # config.hosts = ["example.com", ".example.com"]   # refuse other Host headers
      # config.force_ssl = true                          # HSTS and Secure cookies (TLS at your proxy)
      # config.trust_proxy = true                        # X-Forwarded-For / -Proto from that proxy
      # config.cache_store = :sqlite                     # shared by every worker
      # config.asset_host = "https://cdn.example.com"
      # config.public_file_server.headers = { "Cache-Control" => "public, max-age=86400" }
      # config.action_mailer.delivery_method = :smtp
      # config.action_mailer.smtp_settings = { address: "smtp.example.com", port: 587, user_name: "app", tls: "starttls" }
      #   (the password: SMTP_PASSWORD in the server's environment)
      # config.action_mailer.default_url_options = { host: "example.com" }   # URLs outside a request (mail from jobs); a request's own host is used otherwise
      config.active_storage.service = :local
    end
  RUBY

  #: () -> void
  def self.write_environment_files
    write("config/environments/development.rb", ENV_DEVELOPMENT)
    write("config/environments/test.rb", ENV_TEST)
    write("config/environments/production.rb", ENV_PRODUCTION)
  end
end

# ---- rusp new: the app's layout ----------------------------------------------------
module RuspCLI
  # bin/ holds the app's scripts (rusp, dev, setup) and the compiled
  # binary, bin/<app>; an app named like one of the scripts compiles to
  # build/<app> instead.
  BIN_SCRIPTS = %w[rusp dev setup]

  #: () -> String
  def self.release_binary_path
    BIN_SCRIPTS.include?(app_name) ? "build/#{app_name}" : "bin/#{app_name}"
  end

  # config/application.rb: the Application class (settings for every
  # environment) and then `after`, code that runs once Rusp has loaded.
  #: (String, String) -> String
  def self.application_rb(name, after)
    <<~RUBY + after
      # Settings for every environment. config/environments/<env>.rb
      # override them and environment variables override both; `bin/rusp
      # config` shows where each value came from. The code after the class
      # runs once Rusp has loaded, before the models and controllers.
      module #{camelize(name)}
        class Application < Rusp::Application
          # config.time_zone = "UTC"
          # config.hosts << "#{name}.example.com"
        end
      end
    RUBY
  end

  # A .keep in each folder that starts empty.
  #: (Array[String]) -> void
  def self.write_keeps(dirs)
    dirs.each { |d| write(File.join(d, ".keep"), "") }
  end

  #: (String) -> void
  def self.write_bin_scripts(name)
    write("bin/rusp", "#!/bin/sh\n# The rusp command for this app: RUSP if set, else the one that created\n# the app, else rusp on PATH.\n" \
                      "[ -n \"$RUSP\" ] && exec \"$RUSP\" \"$@\"\n[ -x #{RUSP_CLI.dump} ] && exec #{RUSP_CLI.dump} \"$@\"\nexec rusp \"$@\"\n")
    write("bin/dev", "#!/bin/sh\n# The app in development: rebuilds and reloads on every change.\nexec \"$(dirname \"$0\")/rusp\" server \"$@\"\n")
    write("bin/setup", "#!/bin/sh\n# Checks the toolchain, then creates and migrates the development database.\nset -e\ncd \"$(dirname \"$0\")/..\"\nbin/rusp doctor\nbin/rusp db:migrate\necho \"Ready: bin/dev\"\n")
    BIN_SCRIPTS.each { |s| File.chmod(0o755, "bin/#{s}") }
  end

  CONFIG_YML_DATABASE = <<~YAML
    # SQLite, compiled into the binary. DATABASE_PATH (or DATABASE_URL for
    # PostgreSQL / MySQL) overrides the file at run time.
    default: &default
      adapter: sqlite3

    development:
      <<: *default
      database: db/development.sqlite3

    test:
      <<: *default
      database: db/test.sqlite3

    production:
      <<: *default
      database: db/production.sqlite3
  YAML

  CONFIG_YML_STORAGE = <<~YAML
    # Storage services; config.active_storage.service (config/environments)
    # picks one by name. Kinds: Disk, S3, GCS, AzureStorage.
    test:
      service: Disk
      root: tmp/storage

    local:
      service: Disk
      root: storage

    # amazon:
    #   service: S3
    #   bucket: my-app-uploads
    #   region: us-east-1
    #   (keys: S3_ACCESS_KEY_ID / S3_SECRET_ACCESS_KEY in the environment)
  YAML

  CONFIG_YML_CABLE = <<~YAML
    # WebSocket broadcasts across workers. async: within this server (the
    # default); redis: across servers (REDIS_URL); solid_cable: through the database.
    development:
      adapter: async

    test:
      adapter: test

    production:
      adapter: async
  YAML

  CONFIG_YML_CACHE = <<~YAML
    # Rusp.cache. store: memory (per process, the default), sqlite (shared
    # by every worker) or redis.
    development:
      store: memory

    test:
      store: memory

    production:
      store: memory
  YAML

  CONFIG_YML_QUEUE = <<~YAML
    # Background jobs. queues: the order the job runner takes them in
    # ("*" for any); adapter: database (the default) or redis.
    default: &default
      workers:
        - queues: "*"

    development:
      <<: *default

    test:
      <<: *default

    production:
      <<: *default
  YAML

  # A 1x1 blue PNG (base64), the app's icon until it has its own.
  ICON_PNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNgaPj/HwAEdAJ9kxRfRgAAAABJRU5ErkJggg=="

  #: (Integer, String, String) -> String
  def self.error_page(status, title, text)
    "<!doctype html>\n<html lang=\"en\">\n<head>\n  <meta charset=\"utf-8\">\n  <meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n" \
    "  <title>#{title} (#{status})</title>\n  <style>body{font:16px/1.5 system-ui,sans-serif;max-width:600px;margin:80px auto;padding:0 20px;color:#1d1d1f}</style>\n" \
    "</head>\n<body>\n  <h1>#{title}</h1>\n  <p>#{text}</p>\n</body>\n</html>\n"
  end

  # What every new app gets, API or not: the folders and files Rusp reads
  # (each documented in docs/tooling.md, "The app's layout").
  #: (String, bool) -> void
  def self.write_skeleton(name, api)
    write("config/telemetry.rb", TM_TEMPLATE)
    write_environment_files
    write_keeps(%w[app/controllers/concerns app/models/concerns lib/tasks log script storage tmp tmp/pids tmp/storage vendor
                   vendor/javascript test/controllers test/models test/fixtures/files test/helpers test/integration test/mailers test/system])
    write(".env", "# Environment variables for development (bin/dev, bin/rusp): KEY=value lines,\n# read at boot unless the variable is already set. Never read in production.\n")
    write("config/initializers/content_security_policy.rb", <<~'RUBY')
      # Content Security Policy, sent with every response:
      #   https://developer.mozilla.org/en-US/docs/Web/HTTP/Headers/Content-Security-Policy
      #
      # Rusp.content_security_policy "default-src 'self'; script-src 'self' 'nonce'; object-src 'none'"
      # Rusp.content_security_policy "default-src 'self'", report_only: true   # report violations only
    RUBY
    write("config/locales/en.yml", "en:\n  hello: \"Hello world\"\n")
    write("config/database.yml", CONFIG_YML_DATABASE)
    write("config/storage.yml", CONFIG_YML_STORAGE)
    write("config/cable.yml", CONFIG_YML_CABLE)
    write("config/cache.yml", CONFIG_YML_CACHE)
    write("config/queue.yml", CONFIG_YML_QUEUE)
    write("app/models/application_record.rb", "class ApplicationRecord < ActiveRecord::Base\n  primary_abstract_class\nend\n")
    write("app/helpers/application_helper.rb", "module ApplicationHelper\nend\n")
    write("app/jobs/application_job.rb", "class ApplicationJob < ActiveJob::Base\n  # Retry a job that raised: retry_on SomeError, attempts: 5\nend\n")
    write("app/mailers/application_mailer.rb", "class ApplicationMailer < ActionMailer::Base\n  default from: \"from@example.com\"\n  layout \"mailer\"\nend\n")
    write("app/views/layouts/mailer.html.erb", "<!DOCTYPE html>\n<html>\n  <head>\n    <meta http-equiv=\"Content-Type\" content=\"text/html; charset=utf-8\">\n    <style>\n      /* Email styles need to be inline */\n    </style>\n  </head>\n\n  <body>\n    <%= yield %>\n  </body>\n</html>\n")
    write("app/views/layouts/mailer.text.erb", "<%= yield %>\n")
    write("db/seeds.rb", "# Runs with `rusp db:seed` / `rusp db:reset` (and bin/<app> db:seed).\n# Note.create!(title: \"Welcome\")\n")
    write("public/400.html", error_page(400, "The server cannot process the request due to a client error", "Please check the request and try again."))
    write("public/404.html", error_page(404, "The page you were looking for doesn't exist", "You may have mistyped the address or the page may have moved."))
    write("public/422.html", error_page(422, "The change you wanted was rejected", "Maybe you tried to change something you didn't have access to."))
    write("public/500.html", error_page(500, "We're sorry, but something went wrong", "The error has been logged; please try again later."))
    write("public/robots.txt", "# See https://www.robotstxt.org/robotstxt.html\n")
    File.binwrite("public/icon.png", ICON_PNG.unpack1("m"))
    say "      create  public/icon.png"
    write("public/icon.svg", "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 32 32\"><rect width=\"32\" height=\"32\" rx=\"6\" fill=\"#0b5cad\"/></svg>\n")
    write("Gemfile", "# Gems compiled into the binary with the app (only gems Spinel can\n# compile; see `rusp gems:check` and docs/tooling.md, \"Gems\").\n# gem \"rainbow\"\n")
    write("README.md", "# #{camelize(name)}\n\n```sh\nbin/setup        # check the toolchain, create the database\nbin/dev          # http://localhost:3000, rebuilt on every change\nbin/rusp test    # the tests in test/\nbin/rusp build   # #{release_binary_path}: the whole app, one file to deploy\n```\n")
    write("test/test_helper.rb", TEST_HELPER)
    write("test/application_system_test_case.rb", "# The base class of test/system/*_test.rb (pages driven like a user).\nclass ApplicationSystemTestCase < Rusp::SystemTest\nend\n")
    write(".gitignore", "/build/\n/#{release_binary_path}\n/db/*.sqlite3*\n/log/*\n!/log/.keep\n/storage/*\n!/storage/.keep\n/tmp/*\n!/tmp/.keep\n.env\n/config/master.key\n")
    write_bin_scripts(name)
    # encrypted credentials with a secret_key_base, as `rusp credentials:edit` makes them
    key = credentials_key(true)
    File.write("config/credentials.yml.enc", Rusp::Credentials.encrypt(CREDENTIALS_TEMPLATE + "secret_key_base: #{Rusp::Credentials.generate_key}#{Rusp::Credentials.generate_key}\n", key) + "\n")
    say "      create  config/credentials.yml.enc"
    write_deploy_files(name)
  end
end
