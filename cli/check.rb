# `rusp check [--fix] [--json] [--deep]`: is everything here to build, and
# does the app build? Without a binary, every problem collected, each with
# its fix. It runs in seconds: Spinel's analysis of the whole program
# (which `rusp build` runs anyway, an hour on a big app on a busy machine)
# and the gem probes only with --deep.
#
#   spinel     Spinel at the revision rusp.lock pins (SPINEL_VERSION outside
#              an app, or before the app has a lock)
#   fluxpinel  Spinel's interpreter, for rusp server's reloads and rusp console
#   cc         a C compiler
#   sqlite     the vendored SQLite compiled (static archive, shared library)
#   lock       rusp.lock present and consistent with the Gemfile (cli/spinel_lock.rb)
#   gems       every Gemfile gem resolved, pure Ruby, compiled by Spinel: the
#              source scan of `rusp gems:check` (cli/gems.rb), and with
#              --deep its cached probe; refusals by gem, file, line and construct
#   config     database.yml, storage.yml, cable.yml, cache.yml, queue.yml
#              (unknown keys, adapters and services Rusp has not) and the
#              credentials (key present, decrypts, YAML)
#   code       the build's own steps (routes, the controller and action
#              table, migrations, config/environments, views...) and, with
#              --deep, Spinel's front end over the whole program: `spinel -c`
#              writes the C and stops before the C compiler, and each refusal
#              is reported as `file:line: construct (why)`. Run in a child
#              process (`rusp build --check [--deep]`) so a step that stops
#              the build stops only that part of the check.
#
# Outside an app only the toolchain is checked. --fix first sets up what it
# can, idempotently, and says what it did: Spinel cloned and built at the
# pinned revision into ~/.cache/rusp/spinel/<rev>/ with Fluxpinel (make
# fluxpinel), the vendored SQLite, rusp.lock written or brought in line
# with the Gemfile. It never runs sudo, installs no system package (a
# missing C compiler is reported with the command, and --fix stops), edits
# no app code and removes no gem.
#
# Warnings do not fail the check: methods of app classes named like the
# query-result methods (the dispatch clash the framework rules forbid in
# lib/), and gem constructs Spinel may not follow.
#
# Output: each problem with its fix, then exit 0 (clean) or 1; --json prints
# one JSON document instead, for editors and CI annotations.
module RuspCLI
  $rusp_cli_check = false # `rusp build --check`: spinel -c, problems to tmp/rusp/check_problems.tsv
  $rusp_cli_check_out = +""

  CHECK_FILE = "#{GEN_DIR}/check_problems.tsv"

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
    mkdir_p(gen_dir)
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
    text = "a call Spinel does not compile" if text == "call"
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
  # (tmp/rusp/models/x.rb is app/models/x.rb rewritten).
  #: (String) -> String
  def self.refusal_file(file)
    root = Dir.pwd + "/"
    rel = file.start_with?(root) ? file.delete_prefix(root) : file
    if rel.start_with?("#{gen_dir}/") && !rel.start_with?("#{gen_dir}/main.rb")
      orig = "app/" + rel.delete_prefix("#{gen_dir}/")
      return orig if File.exist?(orig)
    end
    lib = File.join(RUSP_HOME, "lib") + "/"
    return "rusp/lib/" + rel.delete_prefix(lib) if rel.start_with?(lib)
    rel
  end

  # Spinel's refusal lines: [file, line, message, column]; the file as
  # Spinel names it, absolute or relative to the app ("" for an error that
  # names none; "" for a column it does not give).
  #: (String) -> Array[Array[String]]
  def self.spinel_refusal_lines(out)
    res = [["", "", "", ""]].first(0)
    out.each_line do |raw|
      l = raw.chomp
      next unless l.start_with?("spinel: ")
      next if l.include?(": warning: ") || l.match?(/\Aspinel: \d+ refusals?(, nothing written)?\z/)
      m = l.match(/\Aspinel: ([^:\s][^:]*\.rb):(\d+)(?::(\d+))?: (.*)\z/)
      if m
        res << [m[1].to_s, m[2].to_s, m[4].to_s, m[3].to_s]
      elsif l.match?(/\Aspinel: (internal error|error)/)
        res << ["", "", l.delete_prefix("spinel: "), ""]
      end
    end
    res
  end

  # Spinel's refusals, as `file:line: construct (why)` with a fix each:
  # [file, line, "construct (why)", fix, column].
  #: (String) -> Array[Array[String]]
  def self.refusal_rows(out)
    rows = [["", "", "", "", ""]].first(0)
    spinel_refusal_lines(out).each do |r|
      parts = refusal_parts(r[2].to_s)
      file = r[0].to_s.empty? ? "" : refusal_file(r[0].to_s)
      rows << [file, r[1].to_s, "#{parts[0]} (#{parts[1]})", refusal_fix(parts[0], parts[1]), r[3].to_s]
    end
    rows
  end

  # `rusp build`'s summary when Spinel refused the program.
  #: (String) -> void
  def self.print_refusals(out)
    rows = refusal_rows(out)
    return if rows.empty?
    say ""
    rows.each { |r| refusal_report(r) }
    say paint("Spinel refused #{rows.length} construct#{rows.length == 1 ? "" : "s"}", "bold red") + dim(" (`rusp check` lists every problem; full log: #{BUILD_LOG})")
  end

  # One refusal as a compiler error: what, where, the line with a caret
  # under the construct, and the fix.
  #   error: binding (a call Spinel does not compile)
  #     --> app/controllers/calc_controller.rb:4:5
  #      |
  #    4 |     binding.local_variable_get(:x)
  #      |     ^^^^^^^
  #      = fix: pass the values explicitly; there is no run-time scope object
  #: (Array[String]) -> void
  def self.refusal_report(r)
    file = r[0].to_s
    line = r[1].to_s
    col = r[4].to_s
    say "#{paint("error", "bold red")}#{paint(":", "bold")} #{paint(r[2].to_s, "bold")}"
    unless file.empty?
      say "  #{paint("-->", "blue")} #{file}:#{line}#{col.empty? ? "" : ":" + col}"
      src = File.file?(file) ? File.read(file).lines[line.to_i - 1].to_s.chomp : ""
      unless src.empty?
        w = line.length
        start = col.empty? ? src.length - src.lstrip.length : col.to_i - 1
        word = src[start..].to_s[/\A[\w.]+[?!]?/].to_s
        say "#{" " * (w + 1)} #{paint("|", "blue")}"
        say "#{paint(line, "blue")}  #{paint("|", "blue")} #{src}"
        say "#{" " * (w + 1)} #{paint("|", "blue")} #{" " * start}#{paint("^" * (word.empty? ? 1 : word.length), "red")}"
      end
    end
    say "#{" " * (line.length + 1)} #{paint("=", "blue")} #{paint("fix:", "bold")} #{r[3]}"
    say ""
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
    args << "-c" << "-o" << "#{gen_dir}/rusp_check.c"
    buf = IO.popen(args, err: [:child, :out]) { |io| io.read }.to_s
    ok = File.exist?("#{gen_dir}/rusp_check.c")
    File.delete("#{gen_dir}/rusp_check.c") if ok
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
    cred_files = Dir.glob("config/credentials/*.yml.enc").sort
    cred_files.unshift("config/credentials.yml.enc") if File.exist?("config/credentials.yml.enc")
    seen << "credentials" unless cred_files.empty?
    cred_files.each do |f|
      key = Rusp::Credentials.key_for(f)
      if key.empty?
        kp = Rusp::Credentials.key_path_for(f)
        check_add(probs, "config", f, "", "", "no key to decrypt it (no #{kp}, no RUSP_MASTER_KEY or RAILS_MASTER_KEY)",
                  "put the key in #{kp} or RAILS_MASTER_KEY")
        next
      end
      begin
        plain = Rusp::Credentials.decrypt(File.read(f), key)
        begin
          Rusp::Credentials.parse(plain)
        rescue Rusp::CredentialsError => e
          check_add(probs, "config", f, "", "", "the decrypted credentials are not YAML Rusp reads: #{e.message}", "rusp credentials:edit")
        end
      rescue Rusp::CredentialsError => e
        check_add(probs, "config", f, "", "", "cannot decrypt: #{e.message}", "the key does not match: use the key it was written with")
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
    (app_glob("app/**/*.rb") + Dir.glob("lib/**/*.rb")).sort.each do |f|
      next if app_rel(f).start_with?("models/") || app_rel(f).start_with?("views/")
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

  # The command that installs a C compiler here (--fix never runs it).
  #: () -> String
  def self.cc_install_command
    return "xcode-select --install" if darwin?
    return "sudo dnf install gcc make" if File.exist?("/etc/redhat-release") || File.exist?("/etc/fedora-release")
    "sudo apt install build-essential   (Debian, Ubuntu; on Fedora: sudo dnf install gcc make)"
  end

  #: () -> String
  def self.sqlite_shared_path
    name = windows_host? ? "librusp_sqlite3.dll" : (darwin? ? "librusp_sqlite3.dylib" : "librusp_sqlite3.so")
    File.join(sqlite_dir, name)
  end

  # The Spinel revision this directory needs: the app's lock, else (outside
  # an app, or an app with no lock yet) SPINEL_VERSION.
  #: () -> String
  def self.check_wanted_spinel
    rev = lock_spinel(".")
    rev.empty? ? pinned_spinel : rev
  end

  # Is the Spinel in use one --fix installed (so it may build in it)?
  #: () -> bool
  def self.spinel_in_cache?
    spinel_bin.start_with?(spinel_cache_root + "/")
  end

  # How --fix gets Spinel `want` here: "downloads Spinel X with Fluxpinel
  # (25.7 MB)" when the gem has it prebuilt for this machine, else "clones
  # and builds Spinel X".
  #: (String) -> String
  def self.check_spinel_fix_how(want)
    tc = toolchain
    _full, asset = tc ? tc.spinel_asset(want, toolchain_installer.platform) : nil
    asset ? "downloads Spinel #{want[0, 12]} with Fluxpinel (#{toolchain_installer.size_text(asset["size"].to_i)})" : "clones and builds Spinel #{want[0, 12]}"
  end

  # --all and --from DIR of `rusp check --fix`.
  $rusp_check_all = false

  # `rusp check --fix`: sets up everything it can, then the checks run.
  # Idempotent; says what it did. Never runs sudo, installs no system
  # package; of the app's code it only moves the tools' settings from their
  # deprecated places (fix_tool_deprecations). A missing C compiler is
  # reported with the command to run, and the fix stops there.
  #: (Array[String]) -> void
  def self.check_fix(done)
    if capture(["cc", "--version"]).strip.empty?
      say "rusp check --fix: no C compiler. Install one, then run `rusp check --fix` again:"
      say ""
      say "  #{cc_install_command}"
      exit(1)
    end
    require "fileutils"
    $rusp_toolchain_fixing = true # the one command that downloads and builds (cli/toolchain.rb)
    toolchain_fix($rusp_check_all) # downloads: Spinel, the app's database pieces (cli/toolchain.rb)
    want = check_wanted_spinel
    env = ENV["SPINEL"].to_s
    have = spinel_revision
    flux = dev_interpreter
    if !env.empty?
      if !have.empty? && spinel_matches?(have, want)
        done << "Spinel: SPINEL=#{env} is #{have}, the pinned revision"
      else
        done << "Spinel: SPINEL=#{env} is #{have.empty? ? "not a working Spinel" : have}, not #{want[0, 12]}; SPINEL wins, so unset it to use the one --fix installs"
      end
    end
    off = spinel_off_repo
    if env.empty? || have.empty? || !spinel_matches?(have, want) || !off.empty?
      if !have.empty? && spinel_matches?(have, want) && !flux.empty? && off.empty?
        why = RuspLoad.problem(flux) # installed is not enough: does it start here?
        unless why.empty?
          die("Fluxpinel (#{flux}) does not start on this machine; rusp server, console, runner and the db: tasks need it:\n  " +
              why.gsub("\n", "\n  "))
        end
        done << "Spinel #{want[0, 12]}: ready (#{spinel_bin})"
      else
        stale = spinel_cached(want)
        from = stale.empty? ? "" : spinel_origin(stale)
        if !from.empty? && !same_repo?(from, wanted_spinel_repo)
          FileUtils.rm_rf(File.dirname(stale)) # the same revision, from another repository: taken again from the pinned one
          done << "Spinel #{want[0, 12]}: the copy from #{from} is replaced by one from #{wanted_spinel_repo}"
        end
        before = spinel_cached(want)
        before_flux = before.empty? ? false : File.exist?(exe(File.join(File.dirname(before), "bin/fluxpinel")))
        script = File.join(RUSP_HOME, "cli/spinel_install.sh")
        unless system("sh", script, want, spinel_cache_root, spinel_repo, "fluxpinel", wanted_spinel_repo)
          die("could not install Spinel #{want[0, 12]} (see above); `rusp check --fix` again resumes")
        end
        bin = spinel_cached(want)
        if before.empty?
          done << "Spinel #{want[0, 12]}: cloned and built into #{File.dirname(bin)} (found there from now on, no SPINEL needed)"
        else
          done << "Spinel #{want[0, 12]}: installed already (#{bin})"
        end
        done << "Fluxpinel: built (make fluxpinel), for rusp server's instant reloads" unless before_flux
        $rusp_spinel = "" if env.empty? # chosen again: the one just installed
      end
    elsif flux.empty?
      if spinel_in_cache?
        system("sh", File.join(RUSP_HOME, "cli/spinel_install.sh"), want, spinel_cache_root, spinel_repo, "fluxpinel", wanted_spinel_repo)
        done << "Fluxpinel: built in #{File.dirname(spinel_bin)}"
      else
        done << "Fluxpinel: not built in #{File.dirname(spinel_bin)}, which --fix does not change: (cd #{File.dirname(spinel_bin)} && make fluxpinel)"
      end
    end
    had = File.exist?(File.join(sqlite_dir, "librusp_sqlite3.a")) && File.exist?(sqlite_shared_path) &&
          File.exist?(File.join(sqlite_dir, "nofts/librusp_sqlite3.a"))
    if !$rusp_check_all && File.exist?("config/routes.rb") && !app_uses_sqlite?
      # PostgreSQL or MySQL only: Rusp's stand-in, which no other command compiles
      die("could not compile vendor/sqlite/stub.c (see above)") unless build_sqlite("stub") && build_sqlite("stub shared")
      done << "SQLite: Rusp's stand-in ready (the app's databases are PostgreSQL or MySQL)"
    else
      # every library a later command links or loads (with FTS5, without,
      # shared): none of them compiles SQLite afterwards. Outside an app
      # too: a new app's database is SQLite unless `rusp new -d` says so.
      ok = !sqlite_archive(true).empty? && build_sqlite("shared") && build_sqlite("nofts")
      die("could not compile the vendored SQLite (see above)") unless ok
      done << (had ? "SQLite: built (#{sqlite_dir})" : "SQLite: compiled into #{sqlite_dir}")
    end
    # Outside an app, Rusp's C for Fluxpinel compiles (for the apps `rusp
    # new` makes) while the language server downloads and the checks run
    fluxpinel_warm_start unless File.exist?("config/routes.rb")
    toolchain_fix_lsp($rusp_check_all)
    return unless File.exist?("config/routes.rb")
    fix_tool_deprecations(done) # the tools' settings moved to the routes and the admin's controller (cli/modules.rb)
    # An older Rusp's generated sources (build/main.rb...): they live in
    # tmp/rusp/ now (gen_dir), and every other command ignores build/.
    if File.exist?("build/main.rb") || File.exist?("build/db_main.rb")
      FileUtils.rm_rf("build")
      done << "build/: removed (an older Rusp's generated sources; they are in #{gen_dir}/ now)"
    end
    cur = spinel_revision
    if lock_spinel(".").empty?
      if cur.empty?
        done << "rusp.lock: not written (no working Spinel)"
      else
        full = spinel_full_rev(spinel_bin, cur)
        origin = spinel_origin(spinel_bin)
        lock_write(".", full, origin.empty? ? pinned_spinel_repo : origin)
        done << "rusp.lock: written (Spinel #{full[0, 12]}); commit it"
      end
    end
    fix_adapter_hook(done) # the database adapter's gem line (cli/gems.rb)
    fix_error_pages(done) # public/404.html and the rest (cli/environments.rb)
    text = File.exist?(LOCK_FILE) ? File.read(LOCK_FILE) : ""
    check_fix_gems if File.exist?("Gemfile") && !text.empty?
    if File.exist?(LOCK_FILE) && File.read(LOCK_FILE) != text
      done << "rusp.lock: updated to match the Gemfile; commit it"
    elsif !text.empty?
      done << "rusp.lock: matches#{File.exist?("Gemfile") ? " the Gemfile" : ""}"
    end
    fluxpinel_warm(done) # Rusp's C for Fluxpinel, which no other command compiles (cli/toolchain.rb)
  end

  # ---- the database adapter's gem ---------------------------------------------------
  # database.yml's adapter needs its gem in the Gemfile (rusp_sqlite,
  # rusp_pg, rusp_mysql), and a C driver gem (sqlite3, pg, mysql2, trilogy)
  # has the Rusp adapter gem in its place: cli/gems.rb's check and fix.

  #: (Array[Array[String]]) -> void
  def self.check_adapter_hook(probs)
    gems_adapter_check(Dir.pwd).each do |msg|
      check_add(probs, "gems", "Gemfile", "", "", msg.sub(/\s*\(rusp gems:check --fix [^)]*\)\z/, ""), "rusp check --fix (writes the Gemfile line)")
    end
  end

  #: (Array[String]) -> void
  def self.fix_adapter_hook(done)
    gems_adapter_fix(Dir.pwd).each { |d| done << d }
  end

  # rusp.lock's gem lines from a resolution of every group (Gemfile.lock
  # pins them instead when there is one: the lines go).
  #: () -> void
  def self.check_fix_gems
    root = Dir.pwd
    if File.exist?("Gemfile.lock")
      lock_write(root, lock_spinel(root), "")
      return
    end
    decls = gems_parse_gemfile(File.read("Gemfile"), root)
    errors = [""].first(0)
    notes = [""].first(0)
    found = gems_resolve(root, decls, ["*"], errors, notes)
    wanted = decls.map { |d| d.name } + found.map { |g| g.name }
    lock_record_gems(root, wanted, found.reject { |g| g.bundled || g.dir.empty? }.map { |g| [g.name, g.version] })
  end

  # Is rusp.lock consistent with the Gemfile? Problems for gems the Gemfile
  # names that the lock does not pin (no Gemfile.lock), and for lines of
  # gems nothing needs any more.
  #: (Array[Array[String]]) -> void
  def self.check_lock_gems(probs)
    return unless File.exist?(LOCK_FILE)
    pins = lock_gems(".")
    if File.exist?("Gemfile.lock")
      check_add(probs, "lock", LOCK_FILE, "", "", "lists gems, which Gemfile.lock pins", "rusp check --fix (drops the lines)") unless pins.empty?
      return
    end
    unless File.exist?("Gemfile")
      check_add(probs, "lock", LOCK_FILE, "", "", "lists gems, but there is no Gemfile", "rusp check --fix (drops the lines)") unless pins.empty?
      return
    end
    root = Dir.pwd
    decls = gems_parse_gemfile(File.read("Gemfile"), root)
    errors = [""].first(0)
    notes = [""].first(0)
    found = gems_resolve(root, decls, ["*"], errors, notes)
    found.each do |g|
      next if g.bundled || g.dir.empty?
      pin = pins.find { |p| p[0] == g.name }
      if pin.nil?
        check_add(probs, "lock", LOCK_FILE, "", g.name, "does not pin #{g.name} (#{g.wanted_by == "Gemfile" ? "Gemfile" : "needed by #{g.wanted_by}"})",
                  "rusp check --fix (records #{g.name} #{g.version})")
      end
    end
    names = decls.map { |d| d.name } + found.map { |g| g.name }
    pins.each do |p|
      next if names.include?(p[0].to_s)
      check_add(probs, "lock", LOCK_FILE, "", p[0].to_s, "pins #{p[0]} #{p[1]}, which the Gemfile no longer needs", "rusp check --fix (drops the line)")
    end
  end

  # The toolchain: Spinel at the pinned revision, Fluxpinel, a C compiler,
  # the vendored SQLite. Answers whether Spinel is usable for the app.
  #: (Array[Array[String]], Array[Array[String]]) -> bool
  def self.check_toolchain(probs, steps)
    in_app = File.exist?("config/routes.rb")
    want = check_wanted_spinel
    bin = spinel_bin
    have = spinel_revision
    pin_src = in_app && !lock_spinel(".").empty? ? "rusp.lock" : "SPINEL_VERSION"
    usable = !have.empty?
    why = have.empty? && File.exist?(bin) ? RuspLoad.problem(bin) : ""
    if !why.empty?
      check_add(probs, "spinel", "", "", "", "Spinel (#{bin}) does not start: #{why.lines.first.to_s.strip}", why.lines.last.to_s.strip)
      steps << ["spinel", "FAIL", "does not start: #{why.lines.first.to_s.strip}"]
    elsif have.empty?
      check_add(probs, "spinel", "", "", "", bin.empty? ? "Spinel is not installed" : "no working Spinel (#{bin})", "rusp check --fix (#{check_spinel_fix_how(want)} into #{spinel_cache_root})")
      steps << ["spinel", "FAIL", "not found"]
    elsif !spinel_matches?(have, want) && !(in_app && ENV["RUSP_SPINEL_UNLOCKED"] == "1")
      usable = false
      fix = ENV["SPINEL"].to_s.empty? ? "rusp check --fix (builds #{want[0, 12]} into #{spinel_cache_root}; Rusp then uses it)" :
                                         "unset SPINEL (it overrides the pinned one), then rusp check --fix"
      fix += "; or move the app to this Spinel: rusp spinel:update #{have}" if pin_src == "rusp.lock"
      msg = pin_src == "rusp.lock" ? "Spinel mismatch: this app is locked to Spinel #{want[0, 12]} (rusp.lock), but the Spinel in use is #{have} (#{bin})" :
                                     "Spinel #{have} (#{bin}) is not #{want[0, 12]}, the revision this Rusp is verified with (SPINEL_VERSION)"
      check_add(probs, "spinel", pin_src == "rusp.lock" ? LOCK_FILE : "", "", "", msg, fix)
      steps << ["spinel", "FAIL", msg]
    elsif !spinel_off_repo.empty? && !(in_app && ENV["RUSP_SPINEL_UNLOCKED"] == "1")
      usable = false
      msg = "Spinel repository mismatch: #{pin_src} pins Spinel #{want[0, 12]} from #{wanted_spinel_repo}, but the Spinel in use came from #{spinel_off_repo}"
      fix = ENV["SPINEL"].to_s.empty? ? "rusp check --fix (builds it from #{wanted_spinel_repo})" : "unset SPINEL (it overrides the pinned one), then rusp check --fix"
      check_add(probs, "spinel", pin_src == "rusp.lock" ? LOCK_FILE : "", "", "", msg, fix)
      steps << ["spinel", "FAIL", msg]
    else
      steps << ["spinel", "ok", "#{have} (#{bin}), the revision of #{pin_src} (#{wanted_spinel_repo})"]
    end
    flux = dev_interpreter
    why = flux.empty? ? "" : RuspLoad.problem(flux) # each program run once: does it load here?
    if !why.empty?
      check_add(probs, "fluxpinel", "", "", "", "Fluxpinel (#{flux}) does not start: #{why.lines.first.to_s.strip}; rusp server and rusp console need it",
                why.lines.last.to_s.strip)
      steps << ["fluxpinel", "FAIL", "does not start: #{why.lines.first.to_s.strip}"]
    elsif flux.empty?
      fix = have.empty? || spinel_in_cache? || !spinel_matches?(have, want) ? "rusp check --fix (make fluxpinel)" : "(cd #{File.dirname(bin)} && make fluxpinel)"
      check_add(probs, "fluxpinel", "", "", "", "Fluxpinel, Spinel's interpreter, is not built: rusp server recompiles on every change, rusp console cannot run", fix)
      steps << ["fluxpinel", "FAIL", "not built"]
    else
      steps << ["fluxpinel", "ok", flux]
    end
    cc = capture(["cc", "--version"]).lines.first.to_s.strip
    if cc.empty?
      check_add(probs, "cc", "", "", "", "no C compiler (`cc`)", cc_install_command)
      steps << ["cc", "FAIL", "not found"]
    else
      steps << ["cc", "ok", cc]
    end
    arch = File.join(sqlite_dir, "librusp_sqlite3.a")
    if File.exist?(arch) && File.exist?(sqlite_shared_path)
      steps << ["sqlite", "ok", sqlite_dir]
    elsif !in_app || !app_uses_sqlite?
      # (installed the first time an app on SQLite needs it: cli/toolchain.rb)
      steps << ["sqlite", "skip", in_app ? "not used: the app's databases are not SQLite" : "installed when an app on SQLite needs it"]
    else
      check_add(probs, "sqlite", "", "", "", "SQLite, the app's database, is not #{toolchain ? "installed" : "compiled"} yet (#{sqlite_dir})", "rusp check --fix")
      steps << ["sqlite", "FAIL", "not built"]
    end
    usable
  end

  #: (Array[String]) -> void
  def self.check_command(args)
    $rusp_check_all = args.include?("--all")
    $rusp_build_spinel = args.include?("--build-spinel") # (no download: Spinel from source)
    i = args.index("--from")
    $rusp_toolchain_from = File.expand_path(args[i + 1].to_s) if i && !args[i + 1].to_s.empty?
    json = args.include?("--json")
    deep = args.include?("--deep") # Spinel's analysis and the gem probes (slow: rusp build runs them anyway)
    in_app = File.exist?("config/routes.rb")
    done = [""].first(0)
    $rusp_spinner_off = json
    if args.include?("--fix")
      heading "rusp check --fix" unless json # (what it sets up shows as it happens; the summary follows)
      check_fix(done)
      unless json
        done.each { |d| check_item("ok", d, "", "") }
        say ""
      end
    end
    probs = [[""]].first(0)
    warns = [[""]].first(0)
    steps = [["", "", ""]].first(0) # [name, ok/FAIL/skip, detail]

    usable = with_spinner("Checking the toolchain (each program run once)") { check_toolchain(probs, steps) }
    unless $rusp_warm_pid == 0 # (outside an app: Rusp's C for Fluxpinel compiled meanwhile, cli/toolchain.rb)
      warmed = [""].first(0)
      fluxpinel_warm_finish(warmed)
      warmed.each { |d| json ? done << d : check_item("ok", d, "", "") }
    end
    locked = lock_spinel(".")
    have = spinel_revision
    if in_app
      n = probs.length
      if locked.empty?
        check_add(probs, "lock", "", "", "", "no rusp.lock: the app's Spinel is not pinned", "rusp check --fix (writes it from the Spinel in use; commit it)")
      end
      check_lock_gems(probs)
      steps << ["lock", probs.length == n ? "ok" : "FAIL", probs.length == n ? "rusp.lock pins Spinel #{locked[0, 12]}#{File.exist?("Gemfile") ? " and matches the Gemfile" : ""}" : "#{probs.length - n} problem#{probs.length - n == 1 ? "" : "s"}"]

      n = probs.length
      check_adapter_hook(probs) # the database adapter's gem (cli/gems.rb)
      detail = with_spinner(usable && deep ? "Resolving the Gemfile and probing each gem with Spinel" : "Resolving the Gemfile") { check_gems(probs, warns, usable && deep) }
      detail = detail.sub("Spinel is not usable", "probed with --deep") if usable && !deep
      steps << ["gems", probs.length == n ? "ok" : "FAIL", probs.length == n ? detail : "#{probs.length - n} problem#{probs.length - n == 1 ? "" : "s"}"]
      gem_trouble = probs.length > n

      n = probs.length
      detail = check_config(probs)
      steps << ["config", probs.length == n ? "ok" : "FAIL", probs.length == n ? detail : "#{probs.length - n} problem#{probs.length - n == 1 ? "" : "s"}"]

      check_query_names(warns)
      check_tool_deprecations(warns) # the tools' settings in their older places (cli/modules.rb)
      n = probs.length
      if !usable
        steps << ["code", "skip", "needs the pinned Spinel (above)"]
      else
        File.delete(CHECK_FILE) if File.exist?(CHECK_FILE)
        ENV["SPINEL"] = spinel_bin
        out = with_spinner(deep ? "Checking the build steps and Spinel's analysis of the whole app" : "Checking the build steps (routes, controllers, migrations, environments, views)") do
          IO.popen(self_command + ["build", "--check"] + (deep ? ["--deep"] : [""].first(0)), err: [:child, :out]) { |io| io.read }.to_s
        end
        rows = File.exist?(CHECK_FILE) ? File.read(CHECK_FILE).lines.map { |l| l.chomp.split("\t", -1) } : [[""]].first(0)
        rows.each do |r|
          next if gem_trouble && r[4].to_s.start_with?("gems refused")
          probs << [r[0].to_s, r[1].to_s, r[2].to_s, r[3].to_s, r[4].to_s, r[5].to_s]
        end
        if rows.empty? && !out.include?("rusp check: front end ok") && !out.include?("rusp check: build steps ok")
          tail = out.lines.reject { |l| l.include?(": warning: ") }.last(6).join.strip
          check_add(probs, "code", "", "", "", "the build stopped: #{tail}", "run `rusp build` to see it whole")
        end
        what = deep ? "routes, controllers, migrations, environments, views; Spinel's front end" : "routes, controllers, migrations, environments, views (Spinel's analysis: rusp check --deep, or rusp build)"
        steps << ["code", probs.length == n ? "ok" : "FAIL", probs.length == n ? what : "#{probs.length - n} problem#{probs.length - n == 1 ? "" : "s"}"]
      end
    end

    if json
      say "{\"app\": #{json_str(in_app ? app_name : "")}, \"ok\": #{probs.empty?}, " \
          "\"fixed\": [#{done.map { |d| json_str(d) }.join(", ")}], " \
          "\"spinel\": {\"locked\": #{json_str(locked)}, \"active\": #{json_str(have)}, \"path\": #{json_str(spinel_bin)}}, " \
          "\"steps\": [#{steps.map { |s| "{\"name\": #{json_str(s[0])}, \"status\": #{json_str(s[1])}, \"detail\": #{json_str(s[2])}}" }.join(", ")}], " \
          "\"problems\": [#{probs.map { |p| json_problem(p) }.join(", ")}], " \
          "\"warnings\": [#{warns.map { |p| json_problem(p) }.join(", ")}]}"
      exit(probs.empty? ? 0 : 1)
    end
    heading "rusp check  #{in_app ? app_name : "(no app here: the toolchain)"}"
    steps.each { |s| check_item(s[1] == "ok" ? "ok" : (s[1] == "FAIL" ? "fail" : "skip"), s[0], s[2], "") }
    check_app_notes if in_app
    unless probs.empty?
      say ""
      heading "Problems"
      probs.each { |p| check_print(p, "fail") }
    end
    unless warns.empty?
      say ""
      heading "Warnings #{dim("(they do not fail the check)")}"
      warns.each { |p| check_print(p, "warn") }
    end
    say ""
    if probs.empty?
      # (the app builds only as far as --deep looked: plain check stops before Spinel)
      ok_line = deep ? "The app builds." : "No problems found " + dim("(Spinel's analysis: rusp check --deep)")
      say result_mark(true) + (in_app ? ok_line : "Everything Rusp needs is here: rusp new NAME.")
      exit(0)
    end
    fixable = probs.any? { |p| p[5].to_s.start_with?("rusp check --fix") }
    say result_mark(false) + paint("#{probs.length} problem#{probs.length == 1 ? "" : "s"}#{in_app ? ": `rusp build` stops on #{probs.length == 1 ? "it" : "them"}" : ""}.", "red") +
        (fixable && done.empty? ? " `rusp check --fix` sets up what it can." : "") + dim(" (--json for tools)")
    exit(1)
  end

  # The app's operational state, for information (none of it fails the
  # check): the port, the credentials key, tests, .env, the admin panel,
  # telemetry and the dashboard.
  #: () -> void
  def self.check_app_notes
    say ""
    heading "app #{app_name}"
    port = (ENV["PORT"] || "3000").to_i
    port_free?(port) ? check(true, "port #{port}", "free") : warn_line("port #{port}", "in use (set PORT for `rusp server`)")
    if File.exist?("config/credentials.yml.enc")
      key = !Rusp::Credentials.master_key.empty?
      key ? check(true, "credentials key", "present") : warn_line("credentials key", "no config/master.key and no RUSP_MASTER_KEY or RAILS_MASTER_KEY")
    end
    gi = File.exist?(".gitignore") ? File.read(".gitignore") : ""
    warn_line("config/master.key", "not in .gitignore -- never commit it") if File.exist?("config/master.key") && !gi.include?("master.key") && !gi.include?("/config/*.key")
    tests = test_files.size
    tests > 0 ? check(true, "tests", "#{tests} file(s) under test/") : warn_line("tests", "none (rusp generate scaffold writes some)")
    doctor_admin
    doctor_modules # the mounted tools (cli/modules.rb)
    doctor_telemetry
    warn_line(".env", "present; loaded in development only") if File.exist?(".env")
  end

  # A problem (or warning): its category and message, the fix under it.
  #: (Array[String], String) -> void
  def self.check_print(p, state)
    where = p[1].to_s.empty? ? "" : (p[2].to_s.empty? ? "#{p[1]}: " : "#{p[1]}:#{p[2]}: ")
    gem = p[3].to_s.empty? || p[4].to_s.include?(p[3].to_s) ? "" : "[#{p[3]}] "
    check_item(state, p[0].to_s, "#{where}#{gem}#{p[4]}", p[5].to_s.empty? ? "" : "fix: #{p[5]}")
  end
end
