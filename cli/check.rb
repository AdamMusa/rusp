# `rusp check [--json]`: does the app build? Everything `rusp build` would
# stop on, without producing a binary, every problem collected:
#
#   1. spinel  Spinel runs and is the revision of rusp.lock (cli/spinel_lock.rb)
#   2. gems    every Gemfile gem resolved, pure Ruby, compiled by Spinel: the
#              source scan and the cached probe of `rusp gems:check`
#              (cli/gems.rb), refusals by gem, file, line and construct
#   3. config  database.yml, storage.yml, cable.yml, cache.yml, queue.yml
#              (unknown keys, adapters and services Rusp has not) and the
#              credentials (key present, decrypts, YAML)
#   4. code    the build's own steps (routes, the controller and action
#              table, migrations, config/environments, views...) and then
#              Spinel's front end over the whole program: `spinel -c` writes
#              the C and stops before the C compiler, and each refusal is
#              reported as `file:line: construct (why)`. Run in a child
#              process (`rusp build --check`) so a step that stops the build
#              stops only that part of the check.
#
# Warnings do not fail the check: methods of app classes named like the
# query-result methods (the dispatch clash the framework rules forbid in
# lib/), and gem constructs Spinel may not follow.
#
# Output: each problem with its fix, then exit 0 (clean) or 1; --json prints
# one JSON document instead, for editors and CI annotations.
module RuspCLI
  $rusp_cli_check = false # `rusp build --check`: spinel -c, problems to build/check_problems.tsv
  $rusp_cli_check_out = +""

  CHECK_FILE = "build/check_problems.tsv"

  # ---- problems: [category, file, line, gem, message, fix] -------------------------

  #: (Array[Array[String]], String, String, String, String, String, String) -> void
  def self.check_add(list, cat, file, line, gem, msg, fix)
    list << [cat, file, line, gem, msg, fix]
  end

  #: (String) -> String
  def self.check_clean(s)
    s.gsub("\t", " ").gsub("\r", "").gsub("\n", " / ")
  end

  # In `rusp build --check`: a problem for the parent `rusp check`.
  #: (String, String, String, String, String) -> void
  def self.check_record(cat, file, line, msg, fix)
    mkdir_p("build")
    row = [cat, file, line, "", msg, fix].map { |x| check_clean(x) }.join("\t")
    old = File.exist?(CHECK_FILE) ? File.read(CHECK_FILE) : ""
    File.write(CHECK_FILE, old + row + "\n")
  end

  # die's hook in `rusp build --check`: the step that stopped the build.
  #: (String) -> void
  def self.check_record_die(msg)
    return unless $rusp_cli_check
    m = msg.match(/\A([\w.\/-]+\.(?:rb|yml|erb)):(\d+):?\s*(.*)\z/m)
    if m
      check_record("code", m[1].to_s, m[2].to_s, m[3].to_s, "fix the file, then `rusp check` again")
    else
      check_record("code", "", "", msg, msg.include?("rusp.lock") ? "see the message" : "fix what it names, then `rusp check` again")
    end
  end

  # ---- Spinel's refusals ---------------------------------------------------------------

  # A refusal's construct and why: "Module#define_method" / "with a
  # non-literal name is not supported; use a literal Symbol or String".
  #: (String) -> Array[String]
  def self.refusal_parts(msg)
    text = msg.sub(/:\s*node \d+ \(.*\z/m, "").strip
    tick = msg[/\((?:\w+Node) `([^`]+)`\)/, 1].to_s
    if (m = text.match(/\A([A-Z]\w*(?:::\w+)*[#.][\w?!=\[\]]+)\s+(.*)\z/m))
      return [m[1].to_s, m[2].to_s]
    end
    text = text.delete_prefix("unsupported ")
    return [tick, text] unless tick.empty?
    word = text[/\A[\w.#?!]+/].to_s
    [word.empty? ? "construct" : word, text]
  end

  # What to do about a refused construct.
  #: (String, String) -> String
  def self.refusal_fix(construct, why)
    c = construct + " " + why
    return "write the method out, or name it with a literal: Spinel compiles the methods it can see ahead of time" if c.include?("define_method")
    return "write the code statically; a compiled binary has no Ruby parser at run time" if c.match?(/\beval\b/)
    return "call the method by name: a computed send makes every String a possible method name" if c.match?(/\b(send|public_send|__send__)\b/)
    return "define the methods instead of catching missing ones" if c.include?("method_missing")
    return "pass the values explicitly; there is no run-time scope object" if c.include?("binding")
    return "keep the objects in a collection you own" if c.include?("ObjectSpace")
    return "require a literal path: Spinel resolves requires when it compiles" if c.match?(/\b(require|load|autoload)\b/)
    "rewrite it in a form Spinel compiles (docs/limitations.md in Spinel lists them)"
  end

  # An app file path for a refusal in the build's generated copies
  # (build/models/x.rb is app/models/x.rb rewritten).
  #: (String) -> String
  def self.refusal_file(file)
    root = Dir.pwd + "/"
    rel = file.start_with?(root) ? file.delete_prefix(root) : file
    if rel.start_with?("build/") && !rel.start_with?("build/main.rb")
      orig = "app/" + rel.delete_prefix("build/")
      return orig if File.exist?(orig)
    end
    lib = File.join(RUSP_HOME, "lib") + "/"
    return "rusp/lib/" + rel.delete_prefix(lib) if rel.start_with?(lib)
    rel
  end

  # Spinel's refusals, as `file:line: construct (why)` with a fix each:
  # [file, line, "construct (why)", fix].
  #: (String) -> Array[Array[String]]
  def self.refusal_rows(out)
    rows = [["", "", "", ""]].first(0)
    gems_spinel_refusals(out).each do |r|
      parts = refusal_parts(r[2].to_s)
      file = r[0].to_s.empty? ? "" : refusal_file(r[0].to_s)
      rows << [file, r[1].to_s, "#{parts[0]} (#{parts[1]})", refusal_fix(parts[0], parts[1])]
    end
    rows
  end

  # `rusp build`'s summary when Spinel refused the program.
  #: (String) -> void
  def self.print_refusals(out)
    rows = refusal_rows(out)
    return if rows.empty?
    say ""
    say "Spinel refused #{rows.length} construct#{rows.length == 1 ? "" : "s"} (`rusp check` lists every problem):"
    rows.each do |r|
      say "  #{r[0].empty? ? "" : "#{r[0]}:#{r[1]}: "}#{r[2]}"
      say "    fix: #{r[3]}"
    end
  end

  # spinel_compile in `rusp build --check`: the same compile with -c (C
  # only, no C compiler, no link); refusals to the problems file.
  #: (Array[String]) -> bool
  def self.check_spinel(argv)
    o = argv.index("-o")
    args = [""].first(0)
    skip = 0
    argv.each_with_index do |a, i|
      if skip > 0
        skip -= 1
        next
      end
      if i == o
        skip = 1
        next
      end
      if a == "--link"
        skip = 1
        next
      end
      next if a == "--incremental" || a.start_with?("--cc=")
      args << a
    end
    args << "-c" << "-o" << "build/rusp_check.c"
    buf = IO.popen(args, err: [:child, :out]) { |io| io.read }.to_s
    ok = File.exist?("build/rusp_check.c")
    File.delete("build/rusp_check.c") if ok
    $rusp_cli_check_out = buf
    refusal_rows(buf).each { |r| check_record("code", r[0], r[1], r[2], r[3]) }
    if !ok && refusal_rows(buf).empty?
      tail = buf.lines.reject { |l| l.include?(": warning: ") }.last(5).join.strip
      check_record("code", "", "", "Spinel stopped: #{tail}", "see Spinel's message")
    end
    ok
  end

  # ---- 2. gems --------------------------------------------------------------------------

  #: (Array[Array[String]], Array[Array[String]], bool) -> String
  def self.check_gems(probs, warns, probe)
    return "no Gemfile" unless File.exist?("Gemfile")
    root = Dir.pwd
    decls = gems_parse_gemfile(File.read("Gemfile"), root)
    errors = [""].first(0)
    notes = [""].first(0)
    found = gems_resolve(root, decls, ["*"], errors, notes)
    $rusp_cli_forced_int = [""].first(0)
    $rusp_cli_forced_set = true
    found.each { |g| $rusp_cli_forced_int << g.integration unless g.integration.empty? }
    gems_scan(found, gems_app_sources(root))
    if probe
      found.each do |g|
        next if g.bundled || g.dir.empty? || !g.cext.empty? || g.wanted_by != "Gemfile"
        next if found.any? { |d| !d.cext.empty? && gems_depends_on?(found, g, d) }
        next unless g.refused.empty? # refused by the scan already: the probe would only repeat it
        gems_probe(g, found)
      end
    end
    errors.each do |e|
      m = e.match(/\A(\w+)\s+([\w.-]+)/)
      name = m ? m[2].to_s : ""
      fix = e.start_with?("MISSING") ? (e[/`([^`]+)`/, 1].to_s.empty? ? "install or vendor the gem" : "run `#{e[/`([^`]+)`/, 1]}`, or vendor it under vendor/gems/") :
                                       "edit the Gemfile entry"
      check_add(probs, "gems", "Gemfile", "", name, e.sub(/\A\w+\s+/, "").strip, fix)
    end
    found.each do |g|
      next if g.bundled
      alt = GEM_ALTERNATIVES[g.name].to_s
      label = "#{g.name} #{g.version}"
      instead = alt.empty? ? "remove it from the Gemfile (Rusp compiles only gems Spinel can compile into the binary)" :
                             "remove it from the Gemfile; built in instead: #{alt}"
      unless g.cext.empty?
        check_add(probs, "gems", gems_where(g), "", g.name, "#{label} is a C extension: #{g.cext}; Spinel compiles Ruby, not C extensions", instead)
        next
      end
      (g.refused + g.spinel).each do |r|
        loc = r.split("  ").first.to_s
        what = r.delete_prefix(loc).strip
        file = loc.split(":").first.to_s
        line = loc.split(":")[1].to_s
        if line.empty? || !line.match?(/\A\d+\z/)
          check_add(probs, "gems", gems_where(g), "", g.name, "#{label}: #{r}", instead)
        else
          check_add(probs, "gems", File.join(gems_where(g), file), line, g.name, "#{label}: #{what}", instead)
        end
      end
      g.checks.each { |c| check_add(warns, "gems", gems_where(g), "", g.name, "#{label}: #{c}", "`rusp gems:check --verbose`") }
    end
    n = found.count { |g| !g.bundled }
    "#{n} gem#{n == 1 ? "" : "s"} resolved#{probe ? "" : " (source scan only: Spinel is not usable)"}"
  end

  # ---- 3. config files --------------------------------------------------------------------

  DB_KEYS = %w[adapter database host port username user password socket encoding sslmode ssl_mode connect_timeout
               read_timeout timeout_seconds url pool timeout max_connections min_connections checkout_timeout idle_timeout
               reaping_frequency migrations_paths replica database_tasks prepared_statements advisory_locks reconnect
               variables schema_search_path min_messages collation flags statement_limit retries default_timezone
               schema_dump primary]
  DB_ADAPTERS = %w[sqlite3 sqlite postgresql postgres pg postgis mysql2 mysql trilogy mariadb]
  CABLE_KEYS = %w[adapter url channel_prefix connects_to polling_interval message_retention autotrim silence_polling]
  CACHE_KEYS = %w[store database databases connects_to namespace store_options max_age max_size max_entries
                  size_estimate_samples encrypt encryption_context_properties]
  QUEUE_KEYS = %w[adapter workers dispatchers connects_to database]

  # The closest known key, for "did you mean".
  #: (String, Array[String]) -> String
  def self.closest(word, known)
    best = ""
    score = 3
    known.each do |k|
      d = edit_distance(word, k)
      if d < score
        score = d
        best = k
      end
    end
    best
  end

  #: (String, String) -> Integer
  def self.edit_distance(a, b)
    prev = (0..b.length).to_a
    i = 0
    while i < a.length
      cur = [i + 1]
      j = 0
      while j < b.length
        cost = a[i] == b[j] ? 0 : 1
        cur << [cur[j] + 1, prev[j + 1] + 1, prev[j] + cost].min
        j += 1
      end
      prev = cur
      i += 1
    end
    prev[b.length]
  end

  # The line of `key:` in a YAML file (first after `after:` when given).
  #: (String, String, String) -> String
  def self.yml_line(path, key, after)
    seen = after.empty?
    File.read(path).lines.each_with_index do |l, i|
      seen = true if !seen && l.match?(/\A\s*#{Regexp.escape(after)}\s*:/)
      return (i + 1).to_s if seen && l.match?(/\A\s*#{Regexp.escape(key)}\s*:/)
    end
    ""
  end

  #: (String) -> untyped
  def self.check_yml_load(path, probs)
    src = File.read(path)
    src = src.gsub(/<%=.*?%>/m, "x").gsub(/<%.*?%>/m, "")
    YAML.load(src, aliases: true)
  rescue StandardError => e
    check_add(probs, "config", path, e.message[/line (\d+)/, 1].to_s, "", "not valid YAML: #{e.message}", "fix the YAML syntax")
    nil
  end

  #: (Array[Array[String]], String, String, String, untyped, Array[String]) -> void
  def self.check_keys(probs, path, env, scope, cfg, known)
    return unless cfg.is_a?(Hash)
    cfg.each_key do |k|
      key = k.to_s
      next if known.include?(key) || key == "<<"
      near = closest(key, known)
      check_add(probs, "config", path, yml_line(path, key, env), "",
                "#{env}#{scope}: unknown key `#{key}`",
                near.empty? ? "remove it (Rusp reads: #{known.first(8).join(", ")}...)" : "did you mean `#{near}`?")
    end
  end

  #: (Array[Array[String]]) -> String
  def self.check_config(probs)
    seen = [""].first(0)
    path = "config/database.yml"
    if File.exist?(path)
      seen << "database.yml"
      data = check_yml_load(path, probs)
      if !data.nil? && !data.is_a?(Hash)
        check_add(probs, "config", path, "", "", "expected a mapping of environments", "write `development:`, `test:`, `production:` entries")
      elsif data.is_a?(Hash)
        data.each do |env, entry|
          next unless entry.is_a?(Hash)
          multi = entry["primary"].is_a?(Hash)
          entry.each do |name, sub|
            next if multi && !sub.is_a?(Hash)
            break unless multi || name == entry.keys.first # a plain entry: checked once, whole
            cfg = multi ? sub : entry
            scope = multi ? ".#{name}" : ""
            check_keys(probs, path, env.to_s, scope, cfg, DB_KEYS)
            a = cfg.is_a?(Hash) ? cfg["adapter"].to_s : ""
            if !a.empty? && !a.include?("x") && !DB_ADAPTERS.include?(a)
              check_add(probs, "config", path, yml_line(path, "adapter", env.to_s), "", "#{env}#{scope}: adapter `#{a}` is not one Rusp has",
                        "use sqlite3, postgresql or mysql2 (trilogy and mariadb are MySQL too)")
            end
          end
        end
      end
    end
    path = "config/storage.yml"
    if File.exist?(path)
      seen << "storage.yml"
      data = check_yml_load(path, probs)
      if data.is_a?(Hash)
        data.each do |name, cfg|
          next unless cfg.is_a?(Hash)
          svc = cfg["service"].to_s
          keys = STORAGE_KEYS[svc]
          if keys.nil?
            check_add(probs, "config", path, yml_line(path, "service", name.to_s), "", "#{name}: service `#{svc}` is not one Rusp has",
                      "use Disk, S3, GCS or AzureStorage")
            next
          end
          check_keys(probs, path, name.to_s, "", cfg, ["service", "public", "upload"] + keys.map { |k| k[0].to_s })
        end
      end
    end
    [["cable.yml", CABLE_KEYS], ["cache.yml", CACHE_KEYS], ["queue.yml", QUEUE_KEYS]].each do |pair|
      path = "config/#{pair[0]}"
      next unless File.exist?(path)
      seen << pair[0].to_s
      data = check_yml_load(path, probs)
      next unless data.is_a?(Hash)
      data.each do |env, cfg|
        check_keys(probs, path, env.to_s, "", cfg, pair[1])
        next unless pair[0] == "cable.yml" && cfg.is_a?(Hash)
        a = cfg["adapter"].to_s
        unless %w[async test redis solid_cable postgresql database].include?(a) || a.empty?
          check_add(probs, "config", path, yml_line(path, "adapter", env.to_s), "", "#{env}: adapter `#{a}` is not one Rusp has", "use async, redis or solid_cable")
        end
      end
    end
    if File.exist?("config/credentials.yml.enc")
      seen << "credentials"
      key = Rusp::Credentials.master_key
      if key.empty?
        check_add(probs, "config", "config/credentials.yml.enc", "", "", "no key to decrypt it (no config/master.key, no RUSP_MASTER_KEY)",
                  "put the key in config/master.key or RUSP_MASTER_KEY")
      else
        begin
          plain = Rusp::Credentials.decrypt(File.read("config/credentials.yml.enc"), key)
          begin
            YAML.load(plain)
          rescue StandardError => e
            check_add(probs, "config", "config/credentials.yml.enc", "", "", "the decrypted credentials are not valid YAML: #{e.message}", "rusp credentials:edit")
          end
        rescue Rusp::CredentialsError => e
          check_add(probs, "config", "config/credentials.yml.enc", "", "", "cannot decrypt: #{e.message}", "the key does not match: use the key it was written with")
        end
      end
    end
    seen.empty? ? "no config files" : seen.join(", ")
  end

  # ---- warnings: query-name clashes -----------------------------------------------------

  QUERY_NAMES = %w[where order group select limit offset joins includes left_joins distinct having reorder pluck pick
                   ids find_by find_each average minimum maximum exists? many? sole map flat_map sort sort_by values
                   keys group_by uniq compact reverse reject filter min max min_by max_by sum each_with_object inject
                   reduce partition zip tally dig to_h first last]

  # A public method of an app class (not a model: records are those
  # methods) named like a query-result method joins Spinel's dispatch for
  # every such call on a query result, and can change its type.
  #: (Array[Array[String]]) -> void
  def self.check_query_names(warns)
    Dir.glob("{app,lib}/**/*.rb").sort.each do |f|
      next if f.start_with?("app/models/") || f.start_with?("app/views/")
      src = File.read(f)
      priv = false
      src.lines.each_with_index do |l, i|
        priv = true if l.match?(/\A\s*(private|protected)\s*$/)
        priv = false if l.match?(/\A\s*(class|module)\s/)
        next if priv
        m = l.match(/\A\s*def\s+([a-z_]\w*[?!]?)/) || l.match(/\A\s*attr_(?:reader|accessor)\s+:([a-z_]\w*)\s*$/)
        next unless m && QUERY_NAMES.include?(m[1].to_s)
        check_add(warns, "code", f, (i + 1).to_s, "", "method `#{m[1]}` is named like a query-result method: a call on a query result " \
                  "(Post.where(...).#{m[1]}) can dispatch to it and change the result's type", "rename it, or make it private")
      end
    end
  end

  # ---- the command ------------------------------------------------------------------------

  #: (String) -> String
  def self.json_str(s)
    out = +"\""
    s.each_char do |c|
      case c
      when "\"" then out << "\\\""
      when "\\" then out << "\\\\"
      when "\n" then out << "\\n"
      when "\t" then out << "\\t"
      when "\r" then out << "\\r"
      else
        if c.ord < 0x20
          out << "\\u" << c.ord.to_s(16).rjust(4, "0")
        else
          out << c
        end
      end
    end
    out << "\""
    out
  end

  #: (Array[String]) -> String
  def self.json_problem(p)
    keys = %w[category file line gem message fix]
    "{" + keys.each_with_index.map { |k, i| "#{json_str(k)}: #{k == "line" && !p[i].to_s.empty? ? p[i].to_s : json_str(p[i].to_s)}" }.join(", ") + "}"
  end

  #: (Array[String]) -> void
  def self.check_command(args)
    die("not a Rusp app (no config/routes.rb here)") unless File.exist?("config/routes.rb")
    json = args.include?("--json")
    probs = [[""]].first(0)
    warns = [[""]].first(0)
    steps = [["", "", ""]].first(0) # [name, ok/FAIL, detail]

    # 1. Spinel and the lock
    problem = spinel_lock_problem(false)
    usable = problem.empty?
    locked = lock_spinel(".")
    have = spinel_revision
    if usable
      steps << ["spinel", "ok", "#{have} (#{spinel_bin})#{locked.empty? ? ", no rusp.lock yet: the first build writes it" : ", matches rusp.lock"}"]
    else
      first = problem.lines.first.to_s.strip
      fix = problem.include?("mismatch") ? "rusp spinel:install (the locked Spinel), or rusp spinel:update #{have} (move the lock)" : "rusp spinel:install, or SPINEL=/path/to/spinel"
      check_add(probs, "spinel", locked.empty? ? "" : LOCK_FILE, "", "", first, fix)
      steps << ["spinel", "FAIL", first]
    end

    # 2. gems
    n = probs.length
    detail = check_gems(probs, warns, usable)
    steps << ["gems", probs.length == n ? "ok" : "FAIL", probs.length == n ? detail : "#{probs.length - n} problem#{probs.length - n == 1 ? "" : "s"}"]
    gem_trouble = probs.length > n

    # 3. config files
    n = probs.length
    detail = check_config(probs)
    steps << ["config", probs.length == n ? "ok" : "FAIL", probs.length == n ? detail : "#{probs.length - n} problem#{probs.length - n == 1 ? "" : "s"}"]

    # 4. the build's steps and Spinel's front end (a child: `rusp build --check`)
    check_query_names(warns)
    n = probs.length
    if !usable
      steps << ["code", "skip", "needs the locked Spinel (above)"]
    else
      File.delete(CHECK_FILE) if File.exist?(CHECK_FILE)
      ENV["SPINEL"] = spinel_bin
      out = IO.popen([RUSP_CLI, "build", "--check"], err: [:child, :out]) { |io| io.read }.to_s
      rows = File.exist?(CHECK_FILE) ? File.read(CHECK_FILE).lines.map { |l| l.chomp.split("\t", -1) } : [[""]].first(0)
      rows.each do |r|
        next if gem_trouble && r[4].to_s.start_with?("gems refused")
        probs << [r[0].to_s, r[1].to_s, r[2].to_s, r[3].to_s, r[4].to_s, r[5].to_s]
      end
      if rows.empty? && !out.include?("rusp check: front end ok")
        tail = out.lines.reject { |l| l.include?(": warning: ") }.last(6).join.strip
        check_add(probs, "code", "", "", "", "the build stopped: #{tail}", "run `rusp build` to see it whole")
      end
      if gem_trouble && probs.length == n
        steps << ["code", "ok", "the build's steps and Spinel's front end (past the gems above)"]
      else
        steps << ["code", probs.length == n ? "ok" : "FAIL", probs.length == n ? "routes, controllers, migrations, environments, views; Spinel's front end" : "#{probs.length - n} problem#{probs.length - n == 1 ? "" : "s"}"]
      end
    end

    if json
      say "{\"app\": #{json_str(app_name)}, \"ok\": #{probs.empty?}, " \
          "\"spinel\": {\"locked\": #{json_str(locked)}, \"active\": #{json_str(have)}, \"path\": #{json_str(spinel_bin)}}, " \
          "\"steps\": [#{steps.map { |s| "{\"name\": #{json_str(s[0])}, \"status\": #{json_str(s[1])}, \"detail\": #{json_str(s[2])}}" }.join(", ")}], " \
          "\"problems\": [#{probs.map { |p| json_problem(p) }.join(", ")}], " \
          "\"warnings\": [#{warns.map { |p| json_problem(p) }.join(", ")}]}"
      exit(probs.empty? ? 0 : 1)
    end
    say "rusp check  #{app_name}"
    steps.each { |s| say "  #{s[1].ljust(4)}  #{s[0].ljust(7)} #{s[2]}" }
    unless probs.empty?
      say ""
      say "Problems:"
      probs.each { |p| check_print(p) }
    end
    unless warns.empty?
      say ""
      say "Warnings (they do not fail the check):"
      warns.each { |p| check_print(p) }
    end
    say ""
    if probs.empty?
      say "The app builds."
      exit(0)
    end
    say "#{probs.length} problem#{probs.length == 1 ? "" : "s"}: `rusp build` stops on #{probs.length == 1 ? "it" : "them"}. (--json for tools)"
    exit(1)
  end

  #: (Array[String]) -> void
  def self.check_print(p)
    where = p[1].to_s.empty? ? "" : (p[2].to_s.empty? ? "#{p[1]}: " : "#{p[1]}:#{p[2]}: ")
    gem = p[3].to_s.empty? || p[4].to_s.include?(p[3].to_s) ? "" : "[#{p[3]}] "
    say "  #{p[0].ljust(6)}  #{where}#{gem}#{p[4]}"
    say "          fix: #{p[5]}" unless p[5].to_s.empty?
  end
end
