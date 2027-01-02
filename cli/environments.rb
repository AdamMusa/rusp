# config/environments/*.rb: one file per environment (development.rb,
# test.rb, production.rb, and any other: staging.rb), all compiled into
# the binary; the one RUSP_ENV names runs at boot, before Rusp loads
# (see lib/rusp/support/environment.rb).
$rusp_cli_yaml_code = nil

module RuspCLI
  # Settings a config file may set (Rusp::Configuration's writers); any
  # other `config.x` line is commented out by the build, with a warning.
  CONFIG_SETTINGS = %w[log_level log_format log_requests log_sql colorize_logging filter_parameters show_exceptions consider_all_requests_local hosts
                       force_ssl assume_ssl trust_proxy tls_certificate tls_key proxy_hops cache_store asset_host port bind workers threads
                       time_zone database_path database_url migrate_on_boot session_secure session_expire_after
                       security_headers jobs_inline cable_origins require_master_key set
                       action_mailer.delivery_method action_mailer.smtp_settings action_mailer.default_url_options
                       action_mailer.show_previews active_storage.service active_storage.root public_file_server.headers
                       admin.path admin.enabled dashboard.path dashboard.enabled dashboard.public jobs.path jobs.enabled jobs.public
                       mailbox.path mailbox.enabled]

  # Is the key one of the app's own settings (config.x.payments.currency:
  # lib/rusp/support/custom_settings.rb)?
  #: (String) -> bool
  def self.custom_setting?(key)
    key == "x" || key.start_with?("x.")
  end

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

  # ---- code paths of config/application.rb ----------------------------------------

  # The keys of the app's path settings that the build itself reads
  # (rails_path_config); in a config file they do nothing at run time.
  PATH_SETTING_KEYS = %w[paths autoload_paths eager_load_paths autoload_once_paths autoload_lib autoload_lib_once]

  # A loop over a directory listing in a config file:
  #   Dir[Rails.root.join("packs/*")].select { |path| File.directory?(path) }.sort.each do |pack|
  # [indent, glob, variable, filters directories] or nil.
  #: (String) -> Array[String]?
  def self.config_dir_loop(line)
    m = line.match(/\A(\s*)Dir(?:\[|\.glob\(\s*)\s*(?:(?:Rails\.)?root\.join\(\s*)?["']([^"'#]+)["']\s*\)?(?:\.to_s)?\s*[\])](\.select\s*\{[^{}]*\})?(?:\.sort)?\.each\s+do\s*\|(\w+)\|\s*\z/)
    return nil if m.nil?
    [m[1].to_s, m[2].to_s, m[4].to_s, m[3].to_s.include?("directory?") ? "1" : ""]
  end

  # A config file's text with each loop over a directory listing expanded
  # with the directories (or files) the listing has now, its variable
  # replaced by each path as a String literal.
  #: (String) -> String
  def self.config_expand_dir_loops(src)
    lines = src.lines
    out = +""
    i = 0
    while i < lines.size
      l = lines[i].to_s
      lp = config_dir_loop(l)
      j = i + 1
      j += 1 while lp && j < lines.size && lines[j].to_s.rstrip != lp[0].to_s + "end"
      if lp.nil? || j >= lines.size
        out << l
        i += 1
        next
      end
      var = lp[2].to_s
      body = lines[(i + 1)...j].to_a
      Dir.glob(lp[1].to_s).sort.each do |d|
        next if lp[3] == "1" && !File.directory?(d)
        body.each { |b| out << b.gsub(/(?<![\w"'@.])#{var}(?![\w"'])/, d.dump) }
      end
      i = j + 1
    end
    out
  end

  # A path expression of a config file as a path relative to the app, ""
  # when it is not one the build can read: "x", "#{Rails.root}/x",
  # Rails.root.join("a", "b") (or root.join, .to_s), File.join("a", "b").
  #: (String) -> String
  def self.config_path_expr(expr)
    e = expr.strip.sub(/\.to_s\z/, "").sub(/\.to_path\z/, "")
    if (m = e.match(/\A["']([^"']*)["']\z/))
      v = m[1].to_s
      ["\x23{Rails.root}", "\x23{config.root}", "\x23{root}"].each { |pre| v = v.delete_prefix(pre).delete_prefix("/") if v.start_with?(pre) }
      return v.include?("\#{") ? "" : v.delete_suffix("/")
    end
    m = e.match(/\A(?:(?:Rails\.)?root\.join|File\.join)\((.*)\)\z/)
    return "" if m.nil?
    parts = [""].first(0)
    gems_split_args(m[1].to_s).each do |a|
      pm = a.strip.match(/\A["']([^"'#]*)["']\z/)
      return "" if pm.nil?
      parts << pm[1].to_s
    end
    return "" if parts.empty?
    parts.join("/").gsub(%r{/+}, "/").delete_suffix("/")
  end

  # The values a path setting adds: `<< x`, `.push(x, y)`, `.unshift(x)`,
  # `+= [x, y]`, `+= %w[a b]`, `.concat([x])`.
  #: (String) -> Array[String]
  def self.config_path_values(rest)
    r = rest.strip
    out = [""].first(0)
    if (m = r.match(/\A<<\s*(.+)\z/))
      out << config_path_expr(m[1].to_s)
    elsif (m = r.match(/\A\.(?:push|unshift|append|prepend)\(\s*(.*)\)\z/))
      gems_split_args(m[1].to_s).each { |a| out << config_path_expr(a) }
    elsif (m = r.match(/\A(?:\+=|\.concat\()\s*\[(.*)\]\s*\)?\z/))
      gems_split_args(m[1].to_s).each { |a| out << config_path_expr(a) }
    elsif (m = r.match(/\A(?:\+=|\.concat\()\s*%[wW][\[(]([^\])]*)[\])]\s*\)?\z/))
      m[1].to_s.split.each { |a| out << a.delete_suffix("/") }
    end
    out.reject { |x| x.empty? }
  end

  # What config/application.rb (and config/app.rb) say about the app's code
  # folders, read at build time from the settings as written:
  #   config.paths["app"] << File.join(pack, "app")           a folder laid out like app/
  #   config.paths["app/models"] << "x/app/models"            (its app/ is the folder)
  #   config.paths["db/migrate"] << "x/db/migrate"            more migrations
  #   config.paths["config/routes.rb"] << "x/config/routes.rb" more routes
  #   config.paths.add "app/services", eager_load: true       a folder of plain code
  #   config.autoload_paths << Rails.root.join("extras")      (also eager_load_paths, +=, push)
  #   config.autoload_lib(ignore: %w[assets tasks])           lib/ but those folders, as code ("lib")
  # with loops over a directory listing expanded first. Answers [kind, path]
  # pairs, kind "app", "code", "migrate" or "routes", for paths that exist;
  # ["lib", the folders it ignores] for autoload_lib (any other lib/ path
  # is left to the lib/ handling: `require` resolves there).
  #: (String) -> Array[Array[String]]
  def self.rails_path_config(root)
    out = [["", ""]].first(0)
    ["config/application.rb", "config/app.rb"].each do |cf|
      path = File.join(root, cf)
      next unless File.file?(path)
      src = File.read(path)
      here = Dir.pwd
      Dir.chdir(root)
      text = config_expand_dir_loops(src)
      Dir.chdir(here)
      text.each_line do |raw|
        line = raw.strip
        next if line.start_with?("#")
        line = line.sub(/\s+#[^"'{}]*\z/, "")
        if (m = line.match(/\A(?:Rails\.application\.)?config\.paths\[\s*["']([^"']+)["']\s*\](.*)\z/))
          key = m[1].to_s
          config_path_values(m[2].to_s).each { |v| rails_path_add(out, key, v, root) }
        elsif (m = line.match(/\A(?:Rails\.application\.)?config\.paths\.add\s*\(?\s*["']([^"']+)["'](.*)\z/))
          key = m[1].to_s
          with = m[2].to_s[/\bwith:\s*([^,)]+(?:\([^)]*\))?)/, 1].to_s
          v = with.empty? ? key : config_path_expr(with)
          rails_path_add(out, key.start_with?("app/") || key == "app" || key == "db/migrate" || key.start_with?("config/routes") ? key : "code", v, root) unless v.empty?
        elsif (m = line.match(/\A(?:Rails\.application\.)?config\.autoload_lib(?:_once)?\b\s*\(?(.*?)\)?\z/))
          # lib/ is code, as app/services is, but for the folders it ignores
          # (assets, tasks...): ["lib", "assets tasks"]
          ign = m[1].to_s[/ignore:\s*(.*)\z/, 1].to_s
          names = ign.match?(/\A%[wi]/) ? ign.sub(/\A%[wi]./, "").sub(/.\z/, "").split : ign.scan(/["':](\w[\w\/.-]*)/).map { |x| x[0].to_s }
          out << ["lib", names.join(" ")] if File.directory?(File.join(root, "lib")) && out.none? { |o| o[0] == "lib" }
        elsif (m = line.match(/\A(?:Rails\.application\.)?config\.(?:autoload_paths|eager_load_paths|autoload_once_paths)\b(.*)\z/))
          config_path_values(m[1].to_s).each { |v| rails_path_add(out, "code", v, root) }
        end
      end
    end
    out
  end

  #: (Array[Array[String]], String, String, String) -> void
  def self.rails_path_add(out, key, v, root)
    v = v.delete_prefix(File.expand_path(root) + "/").delete_prefix("./")
    return if v.empty? || v.start_with?("/")
    kind = ""
    path = v
    case key
    when "app" then kind = "app"
    when "db/migrate" then kind = "migrate"
    when "config/routes.rb", "config/routes" then kind = "routes"
    when "code" then kind = "code"
    else
      if key.start_with?("app/")
        sub = key.delete_prefix("app/")
        if v.end_with?("/app/" + sub) || v == "app/" + sub
          kind = "app"
          path = v.delete_suffix("/" + sub)
        elsif sub != "views" && sub != "assets" && sub != "javascript"
          kind = "code"
        end
      end
    end
    return if kind.empty? || path == "app" || path == "lib" || path.start_with?("app/") || path.start_with?("lib/")
    full = File.join(root, path)
    return unless kind == "routes" ? File.file?(full) : File.directory?(full)
    out << [kind, path] unless out.any? { |o| o[0] == kind && o[1] == path }
  end

  # A block that configures another library (`Payments.configure do |config|`,
  # not the app's own): the index of its closing `end`, or -1 when lines[i]
  # opens no such block.
  #: (Array[String], Integer) -> Integer
  def self.config_foreign_block_end(lines, i)
    m = lines[i].to_s.match(/\A(\s*)([A-Z][\w:]*)(?:\.[a-z_]+)*\.(?:configure|setup|config)\s+do\s*\|\w+\|\s*\z/)
    return -1 if m.nil? || m[2].to_s == "Rails" || m[2].to_s == "Rusp" || m[2].to_s.start_with?("Rusp::")
    ind = m[1].to_s
    j = i + 1
    while j < lines.size
      return j if lines[j].to_s.rstrip == ind + "end"
      j += 1
    end
    -1
  end

  # Brackets, do/end and if/unless/case/begin/def... blocks opened minus
  # closed on a line (strings skipped).
  #: (String) -> Integer
  def self.config_depth(line)
    code = line.gsub(/"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'/, "\"\"").sub(/\s#.*\z/, "")
    d = code.count("([{") - code.count(")]}")
    d += 1 if code.match?(/\bdo(\s*\|[^|]*\|)?\s*\z/)
    d += 1 if code.match?(/\A\s*(if|unless|while|until|case|begin|def|class|module)\b(?!:)/) && !code.match?(/\bend\s*\z/) # (`if:` is a keyword argument)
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
      lp = config_dir_loop(line)
      if lp
        # a loop over a directory listing that adds code paths: read by the build (rails_path_config)
        k = i + 1
        k += 1 while k < lines.size && lines[k].to_s.rstrip != lp[0].to_s + "end"
        body = k < lines.size ? lines[(i + 1)...k].to_a.join : ""
        if body.match?(/\bconfig\.(paths|autoload_paths|eager_load_paths|autoload_once_paths)\b/)
          (i..k).each { |x| out << "# (read by rusp build) " << lines[x].to_s.lstrip }
          i = k + 1
          next
        end
      end
      j = config_foreign_block_end(lines, i)
      if j >= 0
        # another library's configure block (`Lib.configure do |config|`): its settings are its own
        (i..j).each { |k| out << lines[k].to_s }
        i = j + 1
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
      if PATH_SETTING_KEYS.include?(key.split(".").first.to_s) || key.split(".").first.to_s == "middleware"
        # code paths and Rack middleware: read by the build itself (rails_path_config, cli/rack.rb)
        stmt.each_line { |l| out << "# (read by rusp build) " << l.lstrip }
      elsif CONFIG_SETTINGS.include?(key) || custom_setting?(key)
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
      warn_msg "#{file}: settings Rusp does not use, commented out in the build: #{ignored.map { |x| x.split(" (").first }.uniq.join(", ")}"
    end
    [out, moved]
  end

  # tmp/rusp/environments.rb, loaded before Rusp: storage.yml's services,
  # config/application.rb's settings, then the environment's own file
  # (Rusp.configure, or the `Rails.application.configure do` form). False
  # when the app has none of them.
  #: () -> bool
  def self.compile_environments
    files = Dir.glob("config/environments/*.rb").sort
    app = File.exist?("config/application.rb")
    storage = storage_yml_code
    return false if files.empty? && !app && storage.empty?
    mkdir_p("#{gen_dir}/environments")
    code = +"# Generated by `rusp build` from config/. Do not edit.\n"
    code << storage
    moved_settings = ""
    if app
      r = config_filter(File.read("config/application.rb"), "config/application.rb")
      moved = r[1].to_s
      moved_settings = moved
      unless moved.empty?
        code << "Rusp::Application.configure do |config|\n" << moved << "end\n"
      end
      # what runs after Rusp has loaded: the file without its settings
      body = +""
      r[0].to_s.each_line do |l|
        body << (config_setting(l).empty? || l.lstrip.start_with?("#") ? l : "# (moved to the boot prelude) " + l.lstrip)
      end
      File.write("#{gen_dir}/application.rb", config_strip_moved(body))
    end
    code << "case Rusp.env.name\n" unless files.empty?
    files.each do |f|
      dest = File.join("#{gen_dir}/environments", File.basename(f))
      File.write(dest, config_filter(File.read(f), f)[0].to_s)
      code << "when #{File.basename(f, ".rb").dump}\n"
      code << "  require_relative #{File.expand_path(dest).dump}\n"
    end
    code << "end\n" unless files.empty?
    File.write("#{gen_dir}/environments.rb", code)
    # the settings object only when something configures it: an
    # application.rb whose class body has no settings costs nothing
    !files.empty? || !storage.empty? || (app && !moved_settings.empty?)
  end

  # The moved settings' continuation lines (a hash over several lines)
  # left in tmp/rusp/application.rb, commented out too.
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
    files = Dir.glob("config/initializers/*.rb").sort - $rusp_cli_claimed_initializers
    return "" if files.empty?
    mkdir_p("#{gen_dir}/initializers")
    m = +""
    files.each do |f|
      src = lower_rails_root_path(config_filter(File.read(f), f)[0].to_s).gsub(/^(\s*)Rails\.application\.config\./) { |x| x[/\A\s*/].to_s + "Rusp::Application.config." }
      # `require "somegem/orm"` (inside a gem's setup block): a
      # file of a gem Rusp provides, loaded here before the initializer (a
      # require in a block is not one the compiled program resolves)
      provided_dirs = integrations.select { |i| !i.provides.empty? && integration_in_gemfile?(i) }.map(&:dir)
      src = src.gsub(/^(\s*)require\s*\(?\s*["']([\w\/.-]+)["']\s*\)?\s*$/) do |line|
        ind = Regexp.last_match(1).to_s
        feat = Regexp.last_match(2).to_s
        hit = provided_dirs.map { |d| File.join(d, feat + ".rb") }.find { |x| File.file?(x) }
        if hit.nil?
          line
        else
          m << "require_relative #{hit.delete_suffix(".rb").dump}\n"
          "#{ind}nil # require \"#{feat}\": provided by Rusp, loaded before this file"
        end
      end
      dest = File.join("#{gen_dir}/initializers", File.basename(f))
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
        warn_msg "config/storage.yml: #{name}: service #{svc} is not one Rusp has (Disk, S3, GCS, AzureStorage); ignored"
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
  # environment (tmp/rusp/yaml_settings.rb, loaded with config/application.rb).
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
            warn_msg "config/cable.yml: #{env}: adapter #{a} is not one Rusp has (async, redis, solid_cable); ignored"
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

  # ---- config.x: the app's own settings (lib/rusp/support/custom_settings.rb) ----

  # Methods a value read off config.x answers itself, not settings' names.
  CUSTOM_SETTINGS_OWN = %w[to_s to_i to_f to_a to_h to_sym inspect present? blank? presence nil? empty? each key? dup
                           freeze frozen? class is_a? respond_to? then tap send public_send split strip map call fetch dig]

  # The names the app uses after config.x (config.x.payments.currency:
  # payments, nested; currency), as [name, nested] pairs.
  #: () -> Array[Array[String]]
  def self.custom_settings_names
    out = [[""]].first(0)
    files = Dir.glob("{app,config,lib,test,db}/**/*.{rb,erb}") + app_glob("app/**/*.rb") + Dir.glob("*.rb")
    files.uniq.each do |f|
      next if f.start_with?("#{gen_dir}/") || !File.file?(f)
      File.read(f).each_line do |l|
        next if l.lstrip.start_with?("#")
        l.scan(/\b(?:config|configuration)\.x((?:&?\.[a-z_]\w*[!?]?)+)(\s*\()?/) do |m|
          parts = m[0].to_s.split(/&?\./).reject(&:empty?)
          parts.pop unless m[1].nil? # (a call with arguments: a method of the value)
          parts.each_with_index do |p, i|
            n = p.delete_suffix("!")
            next if n.end_with?("?") || OPTIONS_KEYWORDS.include?(n)
            break if CUSTOM_SETTINGS_OWN.include?(n) || OPTIONS_OWN.include?(n)
            nested = i + 1 < parts.size && !CUSTOM_SETTINGS_OWN.include?(parts[i + 1].to_s.delete_suffix("!"))
            at = out.index { |x| x[0] == n }
            if at.nil?
              out << [n, nested ? "1" : ""]
            elsif nested
              out[at] = [n, "1"]
            end
          end
        end
      end
    end
    out
  end

  # Does the app use config.x?
  #: () -> bool
  def self.custom_settings_used?
    !custom_settings_names.empty?
  end

  # Rusp::CustomSettings' reader, writer and bang reader for each name.
  #: () -> String
  def self.custom_settings_code
    names = custom_settings_names
    return "" if names.empty?
    out = +"# Generated by `rusp build`: the names the app uses after config.x. Do not edit.\n"
    out << "class Rusp::CustomSettings\n"
    names.each do |n, nested|
      out << (nested.empty? ? "  def #{n} = @h[#{n.dump}]\n" : "  def #{n} = rusp_nested(#{n.dump})\n")
      out << "  def #{n}=(v)\n    @h[#{n.dump}] = v\n  end\n"
      out << "  def #{n}!\n    v = @h[#{n.dump}]\n    raise KeyError, #{(":" + n + " is blank").dump} if v.nil?\n    v\n  end\n"
    end
    out << "end\n"
  end

  # Rails.root and Rails.root.join as Pathnames (a String otherwise, which
  # is what most code needs: File.read(Rails.root.join("x")), "#{Rails.root}/x").
  PATHNAME_ROOT_CODE = <<~RUBY
    # Generated by `rusp build`: the app's code uses Pathname's methods on Rails.root. Do not edit.
    require "pathname"

    class Rusp::AppRoot
      def join(*parts)
        Pathname.new(File.join(Dir.pwd, *parts.map { |p| p.to_s }))
      end
    end

    module Rails
      def self.root
        Pathname.new(Dir.pwd)
      end
    end
  RUBY

  # Does the app's code (or its tests) use Pathname's own methods on a path
  # (children, glob, relative_path_from, each_child, dirname of a Pathname,
  # Pathname(...))?
  #: () -> bool
  def self.pathname_root_used?
    (Dir.glob("{app,lib,config}/**/*.rb") + app_glob("app/**/*.rb")).uniq.any? do |f|
      t = File.read(f)
      t.include?("Rails.root") && t.match?(/\.(children|each_child|relative_path_from|glob)\b|\bPathname(\.new)?\(/)
    end
  end

  # Does the app use the alias names of an existing app's code (the
  # application object, the job, mailer and cable base classes; the regex
  # below lists them)?
  # Only then is rusp/support/compat (and the settings object it reopens)
  # compiled in.
  #: (String) -> bool
  def self.compat_names_used?(dir)
    extra = dir == "." ? (app_glob("app/**/*.rb") + app_routes_files) : [""].first(0)
    (Dir.glob(File.join(dir, "{app,config,lib,test,db}/**/*.rb")) + extra).each do |f|
      next if base_only_file?(f)
      return true if File.read(f).match?(/\bRails\.(application|configuration|env|root|logger)\b|\bRails::Application\b|\bActiveJob::Base\b|\bActionMailer::Base\b|\bActionCable::/)
    end
    false
  end

  # Does the build serve embedded files with more than public/'s headers:
  # a frontend's gzip copies and Cache-Control, or public_file_server
  # headers from a config file?
  #: () -> bool
  def self.asset_extras_used?
    return true if ENV["RUSP_ASSET_EXTRAS"] == "1"
    return true if File.exist?("#{gen_dir}/assets.rb") && File.read("#{gen_dir}/assets.rb").match?(/Rusp\.asset_(gzip|cache_control)\(/)
    (Dir.glob("config/environments/*.rb") + Dir.glob("config/application.rb") + Dir.glob("config/initializers/*.rb")).any? do |f|
      File.read(f).lines.any? { |l| !l.lstrip.start_with?("#") && l.include?("public_file_server") }
    end
  end

  # Does the program declare a single-page app route (`spa "/x"` in the
  # routes, Rusp.spa in config)?
  #: (String) -> bool
  def self.spa_used?(src)
    return true if ENV["RUSP_SPA"] == "1"
    files = Dir.glob("config/*.rb") + app_glob("app/**/*.rb") + [src]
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
  # (as tmp/rusp/application.rb), or the older config/app.rb (deprecated: still
  # read, with a warning naming config/application.rb).
  #: () -> String
  def self.app_config_file
    return "config/application.rb" if File.exist?("config/application.rb") || !File.exist?("config/app.rb")
    deprecated_path("config/app.rb", "config/application.rb")
  end

  $rusp_cli_deprecated_paths = [""].first(0) # the older paths this command warned about (deprecated_path)

  # A settings file at its older place: still read for this release, with one
  # warning per command naming where it goes. Answers old.
  #: (String, String) -> String
  def self.deprecated_path(old, new)
    unless $rusp_cli_deprecated_paths.include?(old)
      $rusp_cli_deprecated_paths << old
      status("warning", "#{old} is deprecated: move it to #{new} (still read in this release)")
    end
    old
  end

  # Initializers the build reads itself instead of compiling them with the
  # others (compile_initializers): config/initializers/telemetry.rb, read as
  # the telemetry settings, and those a tool gem's build-time half adds
  # (the admin's config/initializers/admin.rb, loaded with the admin and left
  # out of a build without it).
  $rusp_cli_claimed_initializers = ($rusp_cli_claimed_initializers || [""].first(0)) | ["config/initializers/telemetry.rb"]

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
  # bin/ holds the app's scripts (rusp, dev; setup in a converted app) and
  # the compiled binary, bin/<app>; an app named like one of the scripts
  # compiles to tmp/rusp/<app> instead.
  BIN_SCRIPTS = %w[rusp dev setup]

  #: () -> String
  def self.release_binary_path
    exe(BIN_SCRIPTS.include?(app_name) ? "#{gen_dir}/#{app_name}" : "bin/#{app_name}")
  end

  # config/application.rb: the Application class (settings for every
  # environment) and its commented settings; then `after`, code an app of a kind
  # runs once Rusp has loaded (an API app's CORS). Code that sets things up
  # goes in config/initializers.
  #: (String, String) -> String
  def self.application_rb(name, after)
    <<~RUBY + after
      # Settings for every environment. config/environments/<env>.rb override
      # them and environment variables override both; `bin/rusp config` shows
      # where each value came from. Code that sets things up (feature flags,
      # services) goes in config/initializers/*.rb.
      module #{camelize(name.tr("-", "_"))}
        class Application < Rusp::Application
          # config.time_zone = "UTC"
          # config.hosts << "#{name}.example.com"
          # config.log_level = :info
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
    # (the launcher that ran this command when there is one: the gem's rusp)
    creator = ENV["RUSP_LAUNCHER"].to_s.empty? ? RUSP_CLI : ENV["RUSP_LAUNCHER"].to_s
    write("bin/rusp", "#!/bin/sh\n# The rusp command for this app: RUSP if set, else the one that created\n# the app, else rusp on PATH.\n" \
                      "[ -n \"$RUSP\" ] && exec \"$RUSP\" \"$@\"\n[ -x #{creator.dump} ] && exec #{creator.dump} \"$@\"\nexec rusp \"$@\"\n")
    write("bin/dev", "#!/bin/sh\n# The app in development: rebuilds and reloads on every change.\nexec \"$(dirname \"$0\")/rusp\" server \"$@\"\n")
    # (no bin/setup: `rusp check --fix` installs the toolchain, then
    # `rusp db:migrate` and `bin/dev`, in development)
    %w[rusp dev].each { |s| File.chmod(0o755, "bin/#{s}") if File.exist?("bin/#{s}") }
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

  # public/400.html, 404.html, 422.html and 500.html: Rusp's error pages
  # (lib/rusp/support/error_pages.rb), the app's own files to edit.
  #: () -> void
  def self.write_error_pages
    Rusp::ErrorPages::PAGES.each { |p| write("public/#{p[0]}.html", Rusp::ErrorPages.public_page(p[0].to_s)) }
  end

  # The page `rusp new` wrote before 0.1.0.alpha4 (`rusp check --fix`
  # replaces one left as it was).
  #: (Integer, String, String) -> String
  def self.legacy_error_page(status, title, text)
    "<!doctype html>\n<html lang=\"en\">\n<head>\n  <meta charset=\"utf-8\">\n  <meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n" \
    "  <title>#{title} (#{status})</title>\n  <style>body{font:16px/1.5 system-ui,sans-serif;max-width:600px;margin:80px auto;padding:0 20px;color:#1d1d1f}</style>\n" \
    "</head>\n<body>\n  <h1>#{title}</h1>\n  <p>#{text}</p>\n</body>\n</html>\n"
  end

  LEGACY_ERROR_PAGES = [["400", "The server cannot process the request due to a client error", "Please check the request and try again."],
                        ["404", "The page you were looking for doesn't exist", "You may have mistyped the address or the page may have moved."],
                        ["422", "The change you wanted was rejected", "Maybe you tried to change something you didn't have access to."],
                        ["500", "We're sorry, but something went wrong", "The error has been logged; please try again later."]]

  # `rusp check --fix` in an app: each of Rusp's error pages the app lacks
  # is added, and one still as an older `rusp new` wrote it is replaced;
  # a page the app changed is left alone.
  #: (Array[String]) -> void
  def self.fix_error_pages(done)
    added = [""].first(0)
    Rusp::ErrorPages::PAGES.each do |p|
      code = p[0].to_s
      path = "public/#{code}.html"
      page = Rusp::ErrorPages.public_page(code)
      if File.exist?(path)
        old = File.read(path)
        next if old == page
        was = ""
        LEGACY_ERROR_PAGES.each { |l| was = legacy_error_page(code.to_i, l[1].to_s, l[2].to_s) if l[0] == code }
        next if old != was
      end
      mkdir_p("public")
      File.write(path, page)
      added << path
    end
    done << "error pages: wrote #{added.join(", ")} (Rusp's look; edit them freely)" unless added.empty?
  end

  # What every new app gets, API or not: the folders and files Rusp reads
  # (each documented in docs/tooling.md, "The app's layout").
  #: (String, bool) -> void
  def self.write_skeleton(name, api)
    # Only what a fresh app uses (docs/migrating.md, test/layout_feature_test.rb):
    # the build reads it, the app runs it, or a developer needs it on day one.
    # Folders Rusp creates when it first writes there (log/, tmp/, storage/,
    # db/) and files a generator writes when it is first needed
    # (application_job.rb, application_mailer.rb, the mailer layouts,
    # lib/tasks/*.rake, config/environments/*.rb...) are left out.
    write("app/models/application_record.rb", "class ApplicationRecord < ActiveRecord::Base\n  primary_abstract_class\nend\n")
    # the database adapter gem (rusp new --database=postgresql|mysql; SQLite by default)
    family = gems_new_database_family
    # (Rusp's own gems at this version: `bundle install` finds them, prereleases
    # included, and `rusp upgrade` moves these lines with rusp.lock)
    # (Rusp's tools are gems too, mounted in config/routes.rb: cli/modules.rb)
    gemfile = "source \"https://rubygems.org\"\n\n" \
              "# Gems compiled into the binary with the app: only gems Spinel can compile\n# (rusp gems:check). The database adapter (config/database.yml agrees):\ngem \"#{gems_adapter_gem(family)}\"\n" +
              new_app_tool_gems(api) +
              "\n# Tools for development, never in the release binary: rusp lint, reload on\n# save in rusp server, rusp console, rusp lsp (editors)." +
              NEW_APP_DEV_GROUP.sub("end\n", new_app_dev_tool_gems(api) + "end\n")
    write("Gemfile", gemfile.gsub(/gem "(rusp_\w+)"/) { "gem \"#{$1}\", \"#{RUSP_VERSION}\"" })
    write("config/database.yml", gems_database_yml(family, name)) unless family == "sqlite3"
    write_error_pages
    write("public/icon.svg", "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 32 32\"><rect width=\"32\" height=\"32\" rx=\"6\" fill=\"#0b5cad\"/></svg>\n") unless api
    write("README.md", "# #{camelize(name)}\n\n```sh\nrusp check --fix # install the toolchain (Spinel, SQLite): once\nbin/dev          # http://localhost:3000, rebuilt on every change\nbin/rusp test    # the tests in test/\nbin/rusp build   # #{release_binary_path}: the whole app, one file to deploy\n```\n")
    write(".gitignore", "/#{release_binary_path}\n/db/*.sqlite3*\n/log/\n/storage/\n/tmp/\n.env\n/config/master.key\n")
    write(".github/workflows/ci.yml", CI_WORKFLOW)
    write_bin_scripts(name)
    # encrypted credentials with a secret_key_base, as `rusp credentials:edit` makes them
    credentials_new_app # cli/credentials.rb
    write_deploy_files(name)
  end

  # .github/workflows/ci.yml: the toolchain, the build check (gems
  # included) and the tests, on every push.
  CI_WORKFLOW = <<~YAML
    # Runs on every push and pull request: Rusp and the Spinel of rusp.lock
    # (rusp check --fix: downloaded and verified, kept in the cache), the
    # build check (rusp check: gems, config, code), then the tests.
    name: CI
    on:
      push:
      pull_request:
    jobs:
      test:
        runs-on: ubuntu-latest
        steps:
          - uses: actions/checkout@v4
          - uses: ruby/setup-ruby@v1
            with:
              ruby-version: "3.4"
          - uses: actions/cache@v4
            with:
              path: ~/.cache/rusp
              key: rusp-${{ runner.os }}-${{ runner.arch }}-${{ hashFiles('rusp.lock') }}
          - name: Rusp, its toolchain, and the build check
            run: gem install rusp -v #{RUSP_VERSION} && rusp check --fix
          - name: Tests
            run: rusp test
  YAML
end
