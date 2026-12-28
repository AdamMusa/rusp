# rusp_linter's rules: what `rusp lint` finds in an app's files, line by
# line, before a compile that would fail on it slowly (or succeed and be
# slow, or unsafe). Plain Ruby, run by Ruby (lint.rb), not compiled.
#
# test/framework_rules_feature_test.rb reads Rusp's own lib/ with the same
# source reader (RuspLint.code_lines, RuspLint.strip_comment) and the same
# query and collection names (QUERY_CHAIN, QUERY_RESULT).
module RuspLint
  # A finding: file (relative to the app), line, rule, severity ("error" or
  # "warning"), message (what is wrong and the fix).
  Finding = Struct.new(:file, :line, :rule, :severity, :message)

  # ---- reading source -------------------------------------------------------------

  # Drops a trailing `# ...` that is outside string literals.
  def self.strip_comment(line)
    quote = nil
    prev = ""
    line.each_char.with_index do |ch, i|
      if quote
        quote = nil if ch == quote && prev != "\\"
      elsif ch == '"' || ch == "'"
        quote = ch
      elsif ch == "#" && line[i + 1] != "{"
        return line[0, i]
      end
      prev = ch
    end
    line
  end

  # [line number, code without its comment, the raw line] for every Ruby
  # line of src with code, without heredoc bodies (SQL, C, templates).
  def self.code_lines(src)
    out = []
    heredoc = nil
    src.each_line.with_index(1) do |line, n|
      if heredoc
        heredoc = nil if line.strip == heredoc
        next
      end
      code = strip_comment(line)
      next if code.strip.empty?
      m = code.match(/<<[~-]?(["']?)([A-Z_][A-Z0-9_]*)\1/)
      heredoc = m[2] if m
      out << [n, code, line]
    end
    out
  end

  # The code with string literals' contents blanked (their quotes kept), so
  # that words inside strings ("send it") are not taken for calls.
  def self.blank_strings(code)
    code.gsub(/"(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'/) { |s| s[0] + (" " * (s.length - 2)) + s[-1] }
  end

  # ---- the names a query result is called with ----------------------------------

  # Spinel compiles a call whose receiver it cannot type (a model query
  # returns a boxed value) as a dispatch over every class that defines a
  # method of that name, with one C return type: one class's Integer
  # `group` made Model.where(...).group(...).count untyped, and the
  # `.values.sort` after it reached a String-returning `sort`.
  QUERY_CHAIN = %w[where order group select limit offset joins includes left_joins distinct having
                   reorder rewhere reselect unscope not or none page per from lock readonly references
                   only extending merge in_order_of pluck pick ids find_by find_each average
                   minimum maximum exists? many? sole].freeze
  QUERY_RESULT = %w[map flat_map sort sort_by values keys group_by uniq compact reverse reject filter
                    min max min_by max_by sum each_with_object inject reduce partition zip tally
                    include? dig to_h first last count size].freeze
  # Names whose every definition returns the same kind (an Integer, a
  # boolean), so a dispatch over them keeps its type.
  SAME_KIND = %w[count size include? exists? many?].freeze
  QUERY_NAMES = ((QUERY_CHAIN | QUERY_RESULT) - SAME_KIND).freeze

  # Method names Rusp's runtime already defines on many classes and calls
  # on most requests (`kind`: 17 definitions, about 200 calls in lib/, DB.kind
  # on every statement; `label`: 7): a new class defining one joins those
  # dispatches, each call a wider type switch. `pid` also links Spinel's
  # threaded runtime.
  COMMON_NAMES = %w[kind label pid].freeze

  # ---- the rules ------------------------------------------------------------------

  # id => [severity, what is wrong and the fix]
  RULES = {
    "spinel/send" => ["error", "a call by computed name (send, public_send, method): Spinel compiles every call ahead of time; call the method, or dispatch with a case over the names"],
    "spinel/define-method" => ["error", "define_method with a computed name or a block from a variable: Spinel cannot compile it; write the methods out (or generate them before the build)"],
    "spinel/eval" => ["error", "eval of a string (eval, instance_eval, class_eval, module_eval): the binary has no Ruby parser; write the code, or a block (instance_eval { ... })"],
    "spinel/method-missing" => ["error", "method_missing / respond_to_missing?: Spinel resolves every call at compile time; define the methods"],
    "spinel/ivar-reflection" => ["error", "instance_variable_get/set with a computed name: use attributes or a Hash"],
    "spinel/class-new" => ["error", "Class.new with a superclass that is not a constant: Spinel needs the class hierarchy at compile time; write `class X < Base`"],
    "spinel/object-space" => ["error", "ObjectSpace: not in Spinel's runtime; keep your own registry (an Array or Hash)"],
    "spinel/const-get" => ["error", "a constant looked up by computed name (const_get, const_set, constantize): map the names to classes with a case or a Hash"],
    "spinel/fiber" => ["warning", "Fiber.new: one in the program makes Spinel copy every String argument of every C call; use an Enumerator (Enumerator.new { |y| ... } and next)"],
    "spinel/threads" => ["warning", "Thread, Mutex, Queue or Process.pid links Spinel's threaded runtime into the binary; Rusp's workers are processes (jobs: rusp generate job)"],
    "names/query-method" => ["warning", "a method named like a query or collection method: every untyped query-result call of that name (Model.where(...).NAME) then dispatches to it too, and its return type can break them; rename it"],
    "names/common" => ["warning", "a method name Rusp's runtime already calls on many classes: defining it widens those calls into type switches on every request; choose a more specific name"],
    "security/sql-interpolation" => ["error", "SQL built with \#{...}: user input becomes SQL; use placeholders (where(\"title = ?\", value)) or a Hash (where(title: value))"],
    "security/html-safe" => ["error", "html_safe or raw on request input: it reaches the page unescaped (cross-site scripting); print it with <%= %>, which escapes"],
    "security/open-redirect" => ["error", "redirect_to a request parameter with allow_other_host: anyone can send users to another site with your URL; drop allow_other_host (other hosts are refused), or check the host against a list"],
    "security/mass-assignment" => ["error", "a record built from params without permit: a request can set any column (admin, user_id); use params.require(:x).permit(:a, :b)"],
    "rusp/rails-command" => ["warning", "a rails or rake command: Rusp's is rusp (bin/rusp); rusp lint --fix rewrites it"],
    "rusp/migration-version" => ["warning", "a Migration[x.y] version tag: Rusp ignores it (migrations run the same way in every version); rusp lint --fix drops it"],
    "rusp/ignored-file" => ["warning", "a file Rusp does not read"]
  }.freeze

  # Files a Rusp app has no use for, with why (rusp/ignored-file).
  IGNORED_FILES = {
    "config.ru" => "the binary is the server",
    "config/puma.rb" => "the binary is the server (PORT, RUSP_WORKERS)",
    "config/boot.rb" => "rusp build loads the app in its own order",
    "config/environment.rb" => "rusp build loads the app in its own order",
    "config/bootsnap.rb" => "nothing is loaded at run time, so there is nothing to cache",
    "bin/rails" => "the command is bin/rusp",
    "bin/rake" => "rusp task NAME runs lib/tasks/*.rake",
    "Rakefile" => "rusp task NAME runs lib/tasks/*.rake",
    "bin/thrust" => "the binary serves HTTP (and TLS) itself",
    "bin/jobs" => "jobs run in the app's own workers",
    ".rubocop.yml" => "configuration of a linter Rusp does not run (rusp lint is the linter)"
  }.freeze

  RUBY_GLOBS = %w[app/**/*.rb config/**/*.rb lib/**/*.rb lib/**/*.rake db/migrate/*.rb test/**/*.rb].freeze
  ERB_GLOBS = %w[app/**/*.erb].freeze
  COMMAND_GLOBS = %w[bin/* README.md docs/**/*.md .github/workflows/*.yml].freeze

  # ---- per-line checks --------------------------------------------------------------

  # The rules a line of Ruby breaks: [[rule, detail]].
  def self.ruby_line(code)
    hits = []
    c = blank_strings(code)
    if (m = c.match(/(?:\.|(?<![\w.:@$]))(public_send|__send__|send)\b\s*(\(\s*|\s+)(?=[^\s=)])/)) && !c.match?(/\bdef\s+(self\.)?(public_send|__send__|send)\b/)
      arg = c[m.end(0)..].to_s
      hits << ["spinel/send", m[1]] unless arg.match?(/\A:[a-z_]\w*[?!=]?\s*(,|\)|\z)/)
    end
    hits << ["spinel/send", "method"] if c.match?(/\.method\((?>\s*)(?!:[a-z_]\w*[?!=]?\s*\))/)
    if (m = c.match(/\bdefine_method\b\s*\(?\s*/))
      rest = c[m.end(0)..].to_s
      name_lit = rest.match?(/\A:[a-z_]\w*[?!=]?/)
      blk_var = rest.match?(/\A:[a-z_]\w*[?!=]?\s*,\s*(&|[a-z_@])/)
      hits << ["spinel/define-method", ""] if !name_lit || blk_var
    end
    hits << ["spinel/eval", "eval"] if c.match?(/(?<![\w.:])eval\b\s*[(\s"'%]/)
    if (m = c.match(/\b(instance_eval|class_eval|module_eval)\b/))
      rest = c[m.end(0)..].to_s.lstrip
      hits << ["spinel/eval", m[1]] unless rest.empty? || rest.start_with?("{", "do", "&") || rest.match?(/\A\(\s*&/)
    end
    hits << ["spinel/method-missing", ""] if c.match?(/\bdef\s+(self\.)?(method_missing|respond_to_missing\?)/)
    hits << ["spinel/ivar-reflection", ""] if c.match?(/\binstance_variable_(get|set)\b(?>\s*\(?\s*)(?!:@\w+\s*([,)]|\z))/)
    hits << ["spinel/class-new", ""] if c.match?(/\bClass\.new\s*\((?>\s*)(?![A-Z][\w:]*\s*\))[^)\s]/)
    hits << ["spinel/object-space", ""] if c.match?(/\bObjectSpace\b/)
    hits << ["spinel/const-get", ""] if c.match?(/\bconst_get\b(?>\s*\(?\s*)(?!:[A-Z]\w*\s*([),]|\z))|\bconst_set\b|\.(safe_)?constantize\b/)
    hits << ["spinel/fiber", ""] if c.match?(/\bFiber\.new\b/)
    hits << ["spinel/threads", ""] if c.match?(/(?<![\w:])(Thread|Mutex|Queue|ConditionVariable)\.new\b|\bProcess\.pid\b/)
    hits.concat(security_line(code))
    hits
  end

  # Security rules (Ruby and ERB lines): they read the string literals too.
  def self.security_line(code)
    hits = []
    if code.match?(/\b(where|order|reorder|group|having|joins|select|pluck|from|find_by_sql|count_by_sql|exists\?|execute|delete_all|update_all)\s*\(?\s*"[^"]*#\{/)
      hits << ["security/sql-interpolation", ""]
    end
    input = /\b(params|cookies|request\.(params|query_string|referer|body|headers))\b/
    if (code.match?(/\.html_safe\b/) && code[0, code.index(".html_safe").to_i].match?(input)) ||
       code.match?(/\braw\s*\(?\s*#{input.source}/) || code.match?(/<%==\s*#{input.source}/)
      hits << ["security/html-safe", ""]
    end
    # (redirect_to refuses other hosts unless allow_other_host: says otherwise)
    if code.match?(/\bredirect_to\s*\(?\s*(params\b|request\.(params|referer)\b)/) && code.match?(/\ballow_other_host:\s*(?!false\b)/)
      hits << ["security/open-redirect", ""]
    end
    if code.match?(/\.(new|create!?|update!?|assign_attributes|insert!?|upsert)\s*\(\s*params(\[[^\]]+\]|\.(fetch|require)\([^)]*\))?\s*\)/) || code.match?(/\bparams\b[^#]*\.permit!/)
      hits << ["security/mass-assignment", ""]
    end
    hits
  end

  # rails/rake commands in a script, a workflow or a doc line, with their
  # rewrite (rusp/rails-command): [[from, to]].
  COMMAND_REWRITES = [
    [/\bbundle exec rails\b/, "rusp"], [/\bbundle exec rake\b/, "rusp"],
    [/\bbin\/rails\b/, "bin/rusp"], [/\bbin\/rake\b/, "bin/rusp"],
    [/(?<![\w\/.-])rails (?=(server|s|console|c|dbconsole|db:[\w:]+|generate|g|destroy|d|test|t|routes|runner|r|credentials:\w+|new|assets:\w+)\b)/, "rusp "],
    [/(?<![\w\/.-])rake (?=(db:[\w:]+|test|routes|[\w-]+:[\w:-]+)\b)/, "rusp "]
  ].freeze

  def self.command_line?(line)
    COMMAND_REWRITES.any? { |re, _| line.match?(re) }
  end

  def self.rewrite_commands(line)
    COMMAND_REWRITES.reduce(line) { |l, (re, to)| l.gsub(re, to) }
  end

  MIGRATION_TAG = /\b(ActiveRecord::Migration|Rusp::Migration)\[\d+(\.\d+)?\]/

  # A line's `# rusp:disable rule, rule` (or `all`): the rules not checked on it.
  def self.disabled(raw)
    m = raw.match(/rusp:disable\s+([\w\/, -]+)/)
    m ? m[1].split(/[\s,]+/).reject(&:empty?) : []
  end

  # ---- running ----------------------------------------------------------------------

  # The files to lint under root: every kind's globs, or only those under
  # paths (files or folders, relative to root).
  def self.files(root, paths)
    take = lambda do |globs|
      list = globs.flat_map { |g| Dir.glob(g, base: root) }.select { |f| File.file?(File.join(root, f)) }.uniq.sort
      paths.empty? ? list : list.select { |f| paths.any? { |p| f == p || f.start_with?(p.chomp("/") + "/") } }
    end
    { ruby: take.call(RUBY_GLOBS), erb: take.call(ERB_GLOBS), command: take.call(COMMAND_GLOBS) }
  end

  def self.lint(root, paths = [])
    out = []
    add = lambda do |file, n, rule, raw, detail = ""|
      next if raw && (disabled(raw) & [rule, "all"]).any?
      sev, msg = RULES.fetch(rule)
      msg = "#{detail}: #{msg}" unless detail.empty?
      out << Finding.new(file, n, rule, sev, msg)
    end
    fs = files(root, paths)
    fs[:ruby].each do |f|
      src = File.read(File.join(root, f), encoding: "UTF-8")
      ruby_file(f, src, add)
      if f.start_with?("db/migrate/")
        src.each_line.with_index(1) { |l, n| add.call(f, n, "rusp/migration-version", l) if l.match?(MIGRATION_TAG) }
      end
    end
    fs[:erb].each do |f|
      File.read(File.join(root, f), encoding: "UTF-8").each_line.with_index(1) do |l, n|
        security_line(l).each { |rule, d| add.call(f, n, rule, l, d) }
      end
    end
    fs[:command].each do |f|
      src = File.read(File.join(root, f), encoding: "UTF-8", invalid: :replace)
      next unless src.valid_encoding? && !src.include?("\0") # (a compiled binary under bin/)
      src.each_line.with_index(1) { |l, n| add.call(f, n, "rusp/rails-command", l) if command_line?(l) }
    end
    IGNORED_FILES.each do |f, why|
      next unless File.exist?(File.join(root, f))
      next unless paths.empty? || paths.any? { |p| f == p || f.start_with?(p.chomp("/") + "/") }
      add.call(f, 1, "rusp/ignored-file", nil, why)
    end
    app_checks(root, paths).each do |x|
      raw = File.file?(File.join(root, x.file)) ? File.readlines(File.join(root, x.file), encoding: "UTF-8")[x.line - 1] : nil
      out << x unless raw && (disabled(raw) & [x.rule, "all"]).any?
    end
    out.sort_by { |x| [x.file, x.line, x.rule] }
  end

  # ---- the language server's checks ---------------------------------------------------

  # rusp_lsp's index and checks (gems/rusp_lsp/lsp: plain Ruby that Spinel
  # also compiles), or "" when that gem isn't beside this one.
  def self.lsp_dir
    [ENV["RUSP_HOME"].to_s.empty? ? nil : File.join(ENV["RUSP_HOME"], "gems/rusp_lsp"), File.expand_path("../rusp_lsp", __dir__)].compact.each do |d|
      return d if File.file?(File.join(d, "lsp/calls.rb"))
    end
    ""
  end

  LSP_FILES = %w[text outline routes schema locales index spans checks calls features].freeze

  # `rusp lint --format`: the app's Ruby and views written in the omakase
  # style by rusp_lsp's formatter (Format Document in the editor); the
  # files it changed.
  def self.format(root, paths)
    dir = lsp_dir
    abort "rusp lint --format needs the rusp_lsp gem beside rusp_linter" if dir.empty?
    LSP_FILES.each { |f| require File.join(dir, "lsp", f) }
    fs = files(root, paths)
    done = []
    (fs[:ruby] + fs[:erb]).each do |f|
      next if f.start_with?("db/schema") || f.start_with?("vendor/")
      p = File.join(root, f)
      text = File.read(p, encoding: "UTF-8")
      out = RuspLsp::Features.formatted(f, text)
      next if out == text
      File.write(p, out)
      done << "#{f}: formatted"
    end
    done
  end

  # In an app (config/routes.rb or app.rb): what `rusp lsp` underlines while
  # typing -- undefined methods and constants (`Blog.ne`), wrong argument
  # counts, unknown columns, routes, helpers, templates and translations --
  # as findings named by the diagnostic's code (rusp/undefined-method...).
  def self.app_checks(root, paths)
    out = []
    return out unless File.exist?(File.join(root, "config/routes.rb")) || File.exist?(File.join(root, "app.rb"))
    dir = lsp_dir
    return out if dir.empty?
    LSP_FILES.each { |f| require File.join(dir, "lsp", f) }
    Encoding.default_external = Encoding::UTF_8 # (the index reads files with File.read)
    home = File.expand_path("../..", dir)
    index = RuspLsp::AppIndex.new(File.expand_path(root), home)
    index.load_all
    files = index.ruby_files + index.view_files
    files << index.routes_file unless files.include?(index.routes_file)
    files.each do |f|
      next unless paths.empty? || paths.any? { |p| f == p || f.start_with?(p.chomp("/") + "/") }
      RuspLsp::Checks.run(index, f, index.text(f)).each do |d|
        next if d.severity > RuspLsp::Diag::WARNING
        msg = d.message
        msg += " (fix: #{d.fix_title})" unless d.fix_title.empty? || msg.include?("did you mean")
        out << Finding.new(f, d.line + 1, d.code, d.severity == RuspLsp::Diag::ERROR ? "error" : "warning", msg)
      end
    end
    out
  end

  # The per-line rules of one Ruby file, and the definitions of query or
  # common names in its public methods.
  def self.ruby_file(f, src, add)
    priv = nil # indentation of a bare `private` in force
    code_lines(src).each do |n, code, raw|
      ruby_line(code).each { |rule, d| add.call(f, n, rule, raw, d) }
      ind = code[/\A */].size
      priv = nil if priv && ind < priv && code.match?(/^\s*(class|module|end)\b/)
      priv = ind if code.match?(/^\s*(private|protected)\s*$/)
      names = []
      if (m = code.match(/^\s*def\s+([a-z_]\w*[?!]?)/))
        names << m[1] unless priv && ind == priv
      elsif (m = code.match(/^\s*attr_(reader|accessor)\s+(.*)/))
        names.concat(m[2].scan(/:([a-z_]\w*\??)/).flatten) unless priv && ind == priv
      end
      names.each do |name|
        add.call(f, n, "names/query-method", raw, "`#{name}`") if QUERY_NAMES.include?(name)
        add.call(f, n, "names/common", raw, "`#{name}`") if COMMON_NAMES.include?(name)
      end
    end
  end

  # --fix: the safe mechanical rewrites (migration version tags, rails and
  # rake commands). Answers the files it changed.
  def self.fix(root, paths = [])
    changed = []
    fs = files(root, paths)
    rewrite = lambda do |f, &blk|
      path = File.join(root, f)
      src = File.read(path, encoding: "UTF-8", invalid: :replace)
      next unless src.valid_encoding? && !src.include?("\0")
      new = src.each_line.map { |l| (disabled(l) & ["all"]).any? ? l : blk.call(f, l) }.join
      next if new == src
      File.write(path, new)
      changed << f
    end
    fs[:ruby].select { |f| f.start_with?("db/migrate/") }.each do |f|
      rewrite.call(f) { |_f, l| (disabled(l) & ["rusp/migration-version"]).any? ? l : l.gsub(MIGRATION_TAG) { $1 } }
    end
    fs[:command].each do |f|
      rewrite.call(f) { |_f, l| (disabled(l) & ["rusp/rails-command"]).any? ? l : rewrite_commands(l) }
    end
    changed
  end
end
