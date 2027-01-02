# Integrations: the parts of Rusp that talk to one outside service
# (S3, Google Cloud Storage, Azure, Redis, the mail APIs, Sentry,
# OpenTelemetry, webhook signatures...). Each is one self-contained
# directory -- lib/rusp/integrations/<name>/ today, gems/rusp_<name>/
# once gems land -- with an `integration.rusp` manifest that `rusp build`
# reads. The core never requires or names an integration: integrations
# register themselves with the core's registries (storage services, mail
# delivery methods, cache stores, cable adapters, job queues, rate-limit
# stores, mailbox ingresses, telemetry exporters) when they load.
#
# integration.rusp, one directive per line (# comments):
#
#   name gcs
#   summary Google Cloud Storage service
#   use /Rusp\.storage_service\b[^\n]*:gcs\b/   # the app uses it when its code matches (any `use`)
#   database yes                                 # only in apps with a database (default yes)
#   needs net/http_client                        # a core library (lib/rusp/<path>.rb), loaded first
#   needs support/cache_stores when /cache_store/  # ... only when the app's code matches
#   depends redis                                # another integration, loaded first
#   depends mail_api when /Rusp\.mail_delivery/  # ... only when the app's code matches
#   file gcs.rb                                  # loaded in order
#   file cache.rb when /cache_store\s*=\s*:redis/  # loaded only when the app's code matches
#   adapter postgresql                           # a database adapter: loaded with the database
#                                                # setup when config/database.yml uses it (adapter_requires)
#   provides some_gem                            # Rusp's implementation of that gem's API: a Gemfile line
#                                                # `gem "some_gem"` resolves to this directory ("provided by
#                                                # Rusp") and turns it on, ahead of a copy of the gem itself,
#                                                # until the gem compiles with Rusp as it is
#   replaces some_gem                            # a gem of the old stack this one stands in for, with
#                                                # the same API: `rusp convert` puts gem "rusp_NAME" in its place
#   macro auth user_macro.rb                     # a model macro: the build puts the file's lines in
#                                                # the class in its place (the gem's cli.rb expands it)
#   rewrite /\bfetch_page\(/ rusp_fetch_page(      # the build rewrites the app's controller code, line by
#                                                # line: each match of the regex becomes the replacement
#                                                # (\1..\9: its groups), before Spinel compiles it
#   test_file test_helpers.rb                    # loaded in the test program only (rusp test)
#   app app                                      # a folder laid out like app/ (controllers, views,
#                                                # mailers, helpers) that is one more app folder when the
#                                                # Gemfile turns the integration on; the app's own files
#                                                # win (a view of the same name, a class of its own)
#   model_macro sluggable slug_source ? slug_needed?
#                                                # a model DSL the integration defines (a class method
#                                                # of Rusp::Record): a model line calling it gets these
#                                                # virtual attributes (readers, writers that also call
#                                                # rusp_macro_assign(macro, attr, value), assignable
#                                                # with the others) and, after `?`, the condition
#                                                # methods its validations and callbacks name
#
# The code matched is the app's app/**/*.rb and config/*.rb without
# comment lines (what services_used reads).
module RuspCLI
  # Where integration directories are looked for: RUSP_INTEGRATIONS_PATH
  # (colon-separated), the app's vendor/gems/rusp_* (a vendored first-party
  # gem, cli/gems.rb), lib/rusp/integrations, gems/* (first-party gems and provided packages).
  #: () -> Array[String]
  def self.integration_dirs
    roots = ENV["RUSP_INTEGRATIONS_PATH"].to_s.split(":").reject(&:empty?)
    out = [""]
    out.clear
    roots.each do |r|
      Dir.glob(File.join(r, "*", "integration.rusp")).sort.each { |f| out << File.dirname(f) }
    end
    Dir.glob(File.join(Dir.pwd, "vendor/gems/rusp_*", "integration.rusp")).sort.each { |f| out << File.dirname(f) }
    Dir.glob(File.join(RUSP_HOME, "lib/rusp/integrations", "*", "integration.rusp")).sort.each { |f| out << File.dirname(f) }
    Dir.glob(File.join(RUSP_HOME, "gems", "*", "integration.rusp")).sort.each { |f| out << File.dirname(f) }
    # the first-party gems the framework does not carry (the rusp gem leaves
    # out rusp_pg and rusp_mysql) come from RubyGems (gem install rusp_pg,
    # cli/toolchain.rb installs it when the app's database needs it)
    if File.exist?("Gemfile")
      have = out.map { |d| File.basename(d) }
      gems_installed_first_party.each do |d|
        n = File.basename(d).sub(/-\d[\w.]*\z/, "")
        out << d unless have.include?(n)
      end
    end
    out
  end

  # One manifest: [name, dir, summary, database ("yes"/"no"), adapter (the
  # config/database.yml family it serves, or "")], uses, needs, depends,
  # files ([file, regex source or ""]).
  class Integration
    attr_reader :name, :dir, :summary, :database, :adapter, :uses, :needs, :depends, :files, :rewrites, :replaces, :provides,
                :app_dir, :model_macros, :test_files

    def initialize(dir)
      @dir = dir
      @name = File.basename(dir).sub(/\Arusp_/, "")
      @summary = ""
      @database = "yes"
      @adapter = ""
      @uses = [""]
      @uses.clear
      @needs = [["", ""]]
      @needs.clear
      @depends = [["", ""]]
      @depends.clear
      @files = [["", ""]]
      @files.clear
      @rewrites = [["", ""]]
      @rewrites.clear
      @replaces = [""]
      @replaces.clear
      @provides = [""]
      @provides.clear
      @app_dir = ""
      @test_files = [""].first(0)
      @model_macros = [["", "", ""]].first(0) # [macro, attrs, condition methods] (space-separated)
      path = File.join(dir, "integration.rusp")
      File.read(path).each_line.with_index do |raw, i|
        line = raw.strip
        next if line.empty? || line.start_with?("#")
        if (m = line.match(/\Aname\s+([\w-]+)\z/))
          @name = m[1].to_s
        elsif (m = line.match(/\Asummary\s+(.*)\z/))
          @summary = m[1].to_s
        elsif (m = line.match(/\Ause\s+\/(.*)\/\z/))
          @uses << m[1].to_s
        elsif (m = line.match(/\Adatabase\s+(yes|no)\z/))
          @database = m[1].to_s
        elsif (m = line.match(/\Aadapter\s+(\w+)\z/))
          @adapter = m[1].to_s
        elsif (m = line.match(/\Aneeds\s+([\w\/]+)(?:\s+when\s+\/(.*)\/)?\z/))
          @needs << [m[1].to_s, m[2].to_s]
        elsif (m = line.match(/\Adepends\s+([\w-]+)(?:\s+when\s+\/(.*)\/)?\z/))
          @depends << [m[1].to_s, m[2].to_s]
        elsif (m = line.match(/\Afile\s+([\w\/.-]+\.rb)(?:\s+when\s+\/(.*)\/)?\z/))
          @files << [m[1].to_s, m[2].to_s]
        elsif (m = line.match(/\Aprovides\s+([\w.-]+)\z/))
          @provides << m[1].to_s
        elsif (m = line.match(/\Areplaces\s+([\w.-]+)\z/))
          @replaces << m[1].to_s
        elsif (m = line.match(/\Arewrite\s+\/(.*)\/\s+(\S.*)\z/))
          @rewrites << [m[1].to_s, m[2].to_s]
        elsif line.match?(/\Amacro\s+\w+\s+[\w\/.-]+\.rb\z/)
          nil # a model macro the gem's build-time half expands (read by rusp lsp)
        elsif (m = line.match(/\Atest_file\s+([\w\/.-]+\.rb)\z/))
          @test_files << m[1].to_s
        elsif (m = line.match(/\Aapp\s+([\w\/.-]+)\z/))
          @app_dir = m[1].to_s
        elsif (m = line.match(/\Amodel_macro\s+([a-z_]\w*)((?:\s+[a-z_]\w*)*)(?:\s+\?((?:\s+[a-z_]\w*[?!]?)+))?\z/))
          @model_macros << [m[1].to_s, m[2].to_s.strip, m[3].to_s.strip]
        else
          RuspCLI.die("#{path}:#{i + 1}: cannot read `#{line}`")
        end
      end
    end

    def used_by?(src)
      @uses.any? { |re| src.match?(Regexp.new(re)) }
    end
  end

  # Is the integration turned on by the Gemfile (it provides a gem the
  # Gemfile names, or the Gemfile names gem "rusp_NAME")?
  #: (RuspCLI::Integration) -> bool
  def self.integration_in_gemfile?(i)
    return false unless File.exist?("Gemfile")
    names = gems_gemfile_names(Dir.pwd)
    i.provides.any? { |g| names.include?(g) } || names.include?("rusp_" + i.name)
  end

  # The app folders of the integrations the Gemfile turns on (`app` lines).
  #: () -> Array[String]
  def self.integration_app_roots
    out = [""].first(0)
    return out unless File.exist?("Gemfile")
    integrations.each do |i|
      next if i.app_dir.empty? || !integration_in_gemfile?(i)
      d = File.join(i.dir, i.app_dir)
      out << d if File.directory?(d)
    end
    out
  end

  # The model DSLs of the integrations the Gemfile turns on: [macro, attrs, conditions].
  $rusp_cli_integration_macros = [["", "", ""]].first(0)
  $rusp_cli_integration_macros_dir = ""

  #: () -> Array[Array[String]]
  def self.integration_model_macros
    return $rusp_cli_integration_macros if $rusp_cli_integration_macros_dir == Dir.pwd
    $rusp_cli_integration_macros_dir = Dir.pwd
    out = [["", "", ""]].first(0)
    integrations.each { |i| i.model_macros.each { |mm| out << mm } if !i.model_macros.empty? && integration_in_gemfile?(i) }
    $rusp_cli_integration_macros = out
  end

  #: () -> Array[RuspCLI::Integration]
  # Each manifest parsed once per process while it stays the same file
  # (its size and time): a build asks for the integrations many times,
  # once per gem among others.
  $rusp_cli_integration_memo = {}

  def self.integrations
    seen = {}
    out = []
    integration_dirs.each do |d|
      m = File.join(d, "integration.rusp")
      st = File.stat(m)
      key = "#{st.size} #{st.mtime.to_f}"
      hit = $rusp_cli_integration_memo[d]
      i = hit && hit[0] == key ? hit[1] : Integration.new(d)
      $rusp_cli_integration_memo[d] = [key, i]
      next if seen.key?(i.name) # the first one found wins (RUSP_INTEGRATIONS_PATH first)
      seen[i.name] = true
      out << i
    end
    out
  end

  # The integration that provides the gem `name` (its integration.rusp says
  # `provides name`), or nil.
  #: (String) -> RuspCLI::Integration?
  def self.integration_providing(name)
    integrations.find { |i| i.provides.include?(name) }
  end

  # The app's code as services_used reads it.
  def self.app_source
    files = (app_glob("app/**/*.rb") + Dir.glob("config/**/*.rb")).sort
    files.map { |f| src_read(f).lines.reject { |l| l.lstrip.start_with?("#") }.join }.join("\n") + "\n" + config_detection_text
  end

  # The integrations this app uses, dependencies first.
  def self.integrations_used(src = app_source)
    all = integrations
    order = []
    # its code matches a `use` line, or the Gemfile names it (gem "rusp_<name>", cli/gems.rb)
    all.each { |i| integration_add(all, order, i, 0, src) if i.used_by?(src) || gems_forced_integration?(i.name) }
    order
  end

  def self.integration_add(all, order, i, depth, src)
    return if order.include?(i)
    die("integration #{i.name}: dependency loop") if depth > 16
    i.depends.each do |d|
      next unless d[1].empty? || src.match?(Regexp.new(d[1]))
      dn = d[0]
      dep = all.find { |x| x.name == dn }
      die("integration #{i.name} depends on #{dn}, which is not installed") if dep.nil?
      integration_add(all, order, dep, depth + 1, src)
    end
    order << i
  end

  # Build hook (before config/app.rb): each used integration's core needs and files.
  def self.integrations_requires(m, lib, uses_db, tests = false)
    src = app_source
    integrations_used(src).each do |i|
      next if i.database == "yes" && !uses_db
      next unless i.adapter.empty? # (database adapters: adapter_requires)
      integration_lines(m, lib, i, src)
      i.test_files.each { |f| m << "require_relative #{File.join(i.dir, f.sub(/\.rb\z/, "")).dump}\n" } if tests
    end
    m << gems_telemetry_late(src, uses_db) # time per gem and integration, when telemetry wants it (cli/gems.rb)
  end

  def self.integration_lines(m, lib, i, src)
    i.needs.each do |n|
      m << "require_relative #{File.join(lib, "rusp", n[0]).dump}\n" if n[1].empty? || src.match?(Regexp.new(n[1]))
    end
    i.files.each do |f|
      next unless f[1].empty? || src.match?(Regexp.new(f[1]))
      m << "require_relative #{File.join(i.dir, f[0].sub(/\.rb\z/, "")).dump}\n"
    end
  end

  # Build hook (with the database setup, before tmp/rusp/database): the
  # integration whose `adapter` line names this config/database.yml family
  # (rusp_pg: postgresql, rusp_mysql: mysql2), from wherever the Gemfile's
  # gem resolves (gems/, vendor/gems, RubyGems: integration_dirs).
  def self.adapter_requires(m, lib, family)
    i = integrations.find { |x| x.adapter == family }
    die(missing_gem_message(gems_adapter_gem(family), "config/database.yml uses #{family}")) if i.nil?
    integration_lines(m, lib, i, app_source)
  end

  # The first-party gem that stands in for the gem `name` of the old stack
  # (its integration.rusp says `replaces name`): [gem, summary], or ["", ""].
  #: (String) -> Array[String]
  def self.integration_replacing(name)
    integrations.each do |i|
      next unless i.replaces.include?(name)
      return ["rusp_" + File.basename(i.dir).sub(/\Arusp_/, ""), i.summary]
    end
    ["", ""]
  end

  # The `rewrite` lines of the integrations this app uses, [regex, replacement],
  # read once per build.
  $rusp_cli_rewrites = [["", ""]].first(0)
  $rusp_cli_rewrites_read = false

  #: () -> Array[Array[String]]
  def self.integration_rewrites
    return $rusp_cli_rewrites if $rusp_cli_rewrites_read
    $rusp_cli_rewrites_read = true
    integrations_used.each { |i| i.rewrites.each { |r| $rusp_cli_rewrites << r } }
    $rusp_cli_rewrites
  end

  # The app's controller code with the used integrations' rewrites applied,
  # line by line (so file:line stays right).
  #: (String) -> String
  def self.gen_integration_rewrites(src)
    rws = integration_rewrites
    return src if rws.empty?
    res = rws.map { |r| [Regexp.new(r[0]), r[1]] }
    out = +""
    src.each_line do |line|
      nl = line.end_with?("\n") ? "\n" : ""
      l = line.chomp
      res.each do |r|
        re = r[0]
        next unless l.match?(re)
        acc = +""
        rest = l
        guard = 0
        while (m = rest.match(re)) && guard < 64
          acc << m.pre_match << integration_expand(r[1].to_s, m)
          post = m.post_match
          if m[0].to_s.empty?
            acc << post[0].to_s
            post = post[1..].to_s
          end
          rest = post
          guard += 1
        end
        acc << rest
        l = acc
      end
      out << l << nl
    end
    out
  end

  # A rewrite's replacement with \1..\9 filled in from the match.
  #: (String, MatchData) -> String
  def self.integration_expand(repl, m)
    out = +""
    i = 0
    while i < repl.length
      ch = repl[i].to_s
      nx = repl[i + 1].to_s
      if ch == "\\" && nx.match?(/\A[0-9]\z/)
        out << m[nx.to_i].to_s
        i += 2
        next
      end
      out << ch
      i += 1
    end
    out
  end

  # `rusp integrations`: what is installed and what this app uses.
  def self.list_integrations
    used = File.exist?("config/routes.rb") ? integrations_used.map(&:name) : []
    integrations.each do |i|
      say i.name.ljust(16) + " " + i.summary + (used.include?(i.name) ? "  (used by this app)" : "") + gems_integration_note(i.name)
    end
  end
end
