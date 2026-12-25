# Gems: a Gemfile in the app, resolved from vendor/gems or the local
# RubyGems install, pure-Ruby gems compiled into the binary with the app.
#
#   facet gems:check      resolve the Gemfile and report what Spinel cannot compile
#   facet build           runs the same check first (FACET_GEMS_FORCE=1 to go on anyway)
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
module FacetCLI
  # One `gem` line of the Gemfile.
  class GemDecl
    attr_accessor :name, :reqs, :path, :groups, :autoreq, :note, :line

    def initialize(name)
      @name = name
      @reqs = ""         # "~> 1.2, >= 1.2.1" ("" = any version)
      @path = ""         # path: option (absolute once parsed)
      @groups = [""].first(0)
      @autoreq = ""      # "" = the gem's own name, "-" = require: false
      @note = ""         # an option Facet does not support (git:, github:, ...)
      @line = 0
    end
  end

  # A resolved gem.
  class GemFound
    attr_accessor :name, :version, :dir, :origin, :spec, :require_paths, :deps, :cext,
                  :groups, :wanted_by, :autoreq, :bundled, :refused, :checks, :files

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
    end
  end

  # The gems whose job Facet already does (docs/feature-matrix.md). Shown
  # for a refused gem (C extensions) and as a note for a pure-Ruby one.
  GEM_ALTERNATIVES = {
    "pg" => "PostgreSQL is built in: `adapter: postgresql` in config/database.yml (Facet's own wire-protocol client)",
    "mysql2" => "MySQL is built in: `adapter: mysql2` in config/database.yml (Facet's own client)",
    "trilogy" => "MySQL is built in: `adapter: trilogy` / `mysql2` in config/database.yml",
    "sqlite3" => "SQLite is built in (vendored, linked into every database app)",
    "activerecord" => "Facet::Record is Active Record's API, compiled (docs/feature-matrix.md)",
    "rails" => "Facet is the framework: Rails' API compiled ahead of time",
    "railties" => "Facet is the framework (the facet command is rails' CLI)",
    "actionpack" => "controllers, routing and views are Facet's own",
    "actionview" => "views, helpers and forms are Facet's own",
    "activesupport" => "Facet's core extensions (blank?, present?, 5.minutes) are compiled in when used",
    "actioncable" => "WebSockets are built in (Action Cable protocol, cross-worker broadcasts)",
    "anycable" => "WebSockets are built in (`cable` routes, Facet.cable_adapter :database across servers)",
    "actionmailer" => "mailers are built in (Facet::Mailer, previews, deliver_later)",
    "mail" => "mail is built in (Facet::Mailer; inbound with Facet::Mailbox)",
    "activejob" => "jobs are built in (durable queue in the app's database)",
    "activestorage" => "uploads and attachments are built in (Active Storage's API, S3)",
    "nokogiri" => "no HTML/XML DOM in Facet: Facet::RichText.sanitize sanitizes HTML, and Spinel bundles REXML (require \"rexml/document\") for XML",
    "bcrypt" => "has_secure_password is built in (Facet's own bcrypt, lib/facet/crypto/bcrypt.rb)",
    "bcrypt_pbkdf" => "has_secure_password is built in (bcrypt); there is no ssh key support",
    "puma" => "the HTTP server is Facet's own (event loop, workers, TLS): bin/<app> is the server",
    "falcon" => "the HTTP server is Facet's own: bin/<app> is the server",
    "unicorn" => "the HTTP server is Facet's own: bin/<app> is the server",
    "thin" => "the HTTP server is Facet's own: bin/<app> is the server",
    "webrick" => "the HTTP server is Facet's own: bin/<app> is the server",
    "rack" => "no Rack: requests go through Facet's own server and middleware (Facet.use)",
    "rackup" => "no Rack: bin/<app> is the server",
    "nio4r" => "the event loop is Facet's own (kqueue/epoll)",
    "websocket-driver" => "WebSockets are built in",
    "json" => "JSON is built in (render json:, to_json, JSON.parse); Spinel provides `require \"json\"`",
    "oj" => "JSON is built in (render json:, to_json, JSON.parse)",
    "multi_json" => "JSON is built in (render json:, to_json, JSON.parse)",
    "redis" => "no Redis needed: cache, jobs, rate limits and cable broadcasts use shared memory or the app's database",
    "redis-client" => "no Redis needed: cache, jobs and cable broadcasts are built in",
    "hiredis" => "no Redis needed: cache, jobs and cable broadcasts are built in",
    "sidekiq" => "jobs are built in (Facet jobs: queues, retries, cron, unique jobs, batches)",
    "resque" => "jobs are built in (Facet jobs)",
    "good_job" => "jobs are built in (Facet jobs)",
    "delayed_job" => "jobs are built in (Facet jobs)",
    "solid_queue" => "jobs are built in (Facet jobs, in the app's database)",
    "solid_cache" => "the cache is built in (memory or SQLite)",
    "solid_cable" => "cable broadcasts across servers are built in (Facet.cable_adapter :database)",
    "mission_control-jobs" => "the jobs dashboard is built in (/facet/dashboard)",
    "devise" => "authentication is built in: facet generate authentication",
    "warden" => "authentication is built in: facet generate authentication",
    "rodauth-rails" => "authentication is built in: facet generate authentication",
    "omniauth" => "OAuth sign-in is built in: facet generate oauth github google",
    "omniauth-oauth2" => "OAuth sign-in is built in: facet generate oauth",
    "omniauth-google-oauth2" => "OAuth sign-in is built in: facet generate oauth google",
    "rotp" => "TOTP two-factor is built in (Facet::TOTP; facet generate authentication)",
    "devise-two-factor" => "TOTP two-factor is built in (facet generate authentication)",
    "rqrcode" => "QR codes are built in (Facet's qr_code service)",
    "jwt" => "API tokens are built in (has_api_tokens, abilities, expiry)",
    "pundit" => "authorization policies are built in: facet generate policy",
    "cancancan" => "authorization policies are built in: facet generate policy",
    "action_policy" => "authorization policies are built in: facet generate policy",
    "image_processing" => "image variants are built in (vips/ImageMagick/sips through the command line)",
    "mini_magick" => "image variants are built in",
    "ruby-vips" => "image variants are built in",
    "aws-sdk-s3" => "the S3 service is built in (SigV4 over Facet's HTTP/TLS; R2 and MinIO by endpoint)",
    "kaminari" => "pagination is built in (page/per, paginate, the view helper)",
    "pagy" => "pagination is built in (page/per, paginate, the view helper)",
    "will_paginate" => "pagination is built in",
    "pg_search" => "full-text search is built in (searchable/search)",
    "ransack" => "filters and search are built in (scopes, searchable)",
    "discard" => "soft deletes are built in (soft_deletes)",
    "paranoia" => "soft deletes are built in (soft_deletes)",
    "jbuilder" => "JSON serializers are built in (Facet::Resource, facet generate serializer)",
    "active_model_serializers" => "JSON serializers are built in (Facet::Resource)",
    "blueprinter" => "JSON serializers are built in (Facet::Resource)",
    "rack-cors" => "CORS is built in (Facet.cors)",
    "rack-attack" => "rate limiting is built in (rate_limit)",
    "dotenv" => ".env is loaded at boot in development (docs/tooling.md)",
    "dotenv-rails" => ".env is loaded at boot in development (docs/tooling.md)",
    "factory_bot" => "factories are built in (test/factories.rb, Facet.factory)",
    "factory_bot_rails" => "factories are built in (test/factories.rb)",
    "capybara" => "system tests are built in (Facet::SystemTest, no browser)",
    "minitest" => "tests are built in: facet test",
    "rspec-rails" => "tests are built in: facet test (Minitest-style)",
    "flipper" => "feature flags are built in (Facet.feature, facet features)",
    "turbo-rails" => "Turbo is vendored and built in",
    "stimulus-rails" => "import maps and JavaScript assets are built in",
    "importmap-rails" => "import maps are built in (config/importmap.rb)",
    "propshaft" => "the asset pipeline is built in (fingerprinted, embedded in the binary)",
    "sprockets" => "the asset pipeline is built in",
    "view_component" => "components with slots are built in (facet generate component)",
    "lograge" => "request logs are built in (FACET_LOG_FORMAT=json)",
    "rack-mini-profiler" => "telemetry and the live dashboard are built in",
    "bootsnap" => "not needed: the app is compiled",
    "spring" => "not needed: the app is compiled",
    "listen" => "facet server watches and reloads by itself",
    "tzinfo" => "time zones for the scheduler are built in",
    "ffi" => "Spinel bundles the ffi gem's API (packages/ffi); Facet's own C glue uses Spinel's FFI",
    "msgpack" => "no MessagePack in Facet; JSON and Marshal-free sessions are built in",
    "i18n" => "i18n is built in (config/locales/*.yml, t, l)",
    "rails-i18n" => "i18n is built in (config/locales/*.yml)",
    "kamal" => "a deploy tool, not app code: keep it in the :development group (docs/deploy.md)"
  }

  # Gem names Spinel provides as its own library (the bundled packages and
  # the runtime's features): their `require` already resolves, so the
  # installed gem is not put on the -I path (it would shadow Spinel's).
  GEMS_SPINEL_PROVIDED = %w[english io-console io-nonblock io-wait net-http net-smtp net-protocol monitor socket stringio strscan json time]

  $facet_cli_gem_dirs = [""].first(0)
  $facet_cli_gem_rubygems = [""].first(0)
  $facet_cli_gem_rubygems_read = false

  # The -I roots of the resolved gems (spinel_compile, websockets_used?).
  #: () -> Array[String]
  def self.gems_include_args
    out = [""].first(0)
    $facet_cli_gem_dirs.each do |d|
      out << "-I"
      out << d
    end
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
  # (git:, github:, gemspec) is kept with a note: Facet does not fetch.
  #: (String, String) -> Array[FacetCLI::GemDecl]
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
          d.note = "`#{key}:` is not supported (Facet never fetches): vendor the gem under vendor/gems/#{name}-VERSION or use `path:`" if d.note.empty?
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
          d.note = "a `git` block is not supported (Facet never fetches): vendor the gem under vendor/gems/#{name}-VERSION" if d.note.empty?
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

  # ---- where gems are --------------------------------------------------------------

  # The RubyGems directories: FACET_GEM_PATH (colon-separated; set it empty
  # to use vendor/gems only), else `gem env gempath`, read once.
  #: () -> Array[String]
  def self.gems_rubygems_dirs
    return $facet_cli_gem_rubygems if $facet_cli_gem_rubygems_read
    $facet_cli_gem_rubygems_read = true
    env = ENV["FACET_GEM_PATH"]
    raw = env.nil? ? "" : env.to_s
    if env.nil?
      lines = capture(["sh", "-c", "gem env gempath 2>/dev/null"]).split("\n").map { |l| l.strip }.reject { |l| l.empty? }
      raw = lines.last.to_s
    end
    raw.split(":").each do |d|
      $facet_cli_gem_rubygems << d if !d.empty? && Dir.exist?(d) && !$facet_cli_gem_rubygems.include?(d)
    end
    $facet_cli_gem_rubygems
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

  # Installed copies of a gem: [version, dir, origin, gemspec file], vendor/gems first.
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
  #: (FacetCLI::GemFound) -> void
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
    if g.cext.empty?
      g.require_paths.each do |p|
        %w[so bundle dll dylib].each do |x|
          bin = Dir.glob(File.join(g.dir, p, "**/*." + x)).first.to_s
          g.cext = "it ships a compiled library (#{bin.delete_prefix(g.dir + "/")})" if g.cext.empty? && !bin.empty?
        end
      end
    end
  end

  # Is this gem one of Spinel's own libraries?
  #: (String) -> bool
  def self.gems_spinel_provided?(name)
    return true if GEMS_SPINEL_PROVIDED.include?(name)
    Dir.exist?(File.join(File.dirname(SPINEL), "packages", name))
  end

  # ---- resolution ----------------------------------------------------------------

  # Resolves the Gemfile's gems of the given groups ("*" = all) and their
  # runtime dependencies. Answers the gems found; problems (missing gems,
  # conflicts, unsupported options) go to `errors`, remarks to `notes`.
  #: (String, Array[FacetCLI::GemDecl], Array[String], Array[String], Array[String]) -> Array[FacetCLI::GemFound]
  def self.gems_resolve(root, decls, groups, errors, notes)
    found = [GemFound.new("")].first(0)
    pins = gems_lockfile(File.join(root, "Gemfile.lock"))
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
      else
        want = pin.empty? ? reqs : (reqs.empty? ? "= #{pin}" : "#{reqs}, = #{pin}")
        cands = gems_candidates(name, root)
        best = ["", "", "", ""]
        cands.each do |c|
          next unless gems_satisfies?(c[0].to_s, want)
          better = best[1].empty? ||
                   (c[2] == "vendor/gems" && best[2] != "vendor/gems") ||
                   (c[2] == best[2] && gems_vcmp(c[0].to_s, best[0].to_s) > 0)
          best = c if better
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
      File.read(f).each_line do |line|
        code = line.lstrip
        next if code.start_with?("#")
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

  #: (String) -> Array[Array[String]]
  def self.gems_line_findings(raw)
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
    if code.match?(/(\A|[\s;(])(include|prepend|extend)\s*\(?\s*(Module\.new\b|[a-z_@])/) && !code.match?(/(include|prepend|extend)\s*\(?\s*self\b/)
      out << ["refused", "include/prepend/extend of a module named by an expression, not a constant"]
    end
    if code.match?(/[a-z_@]\w*\.(include|prepend)[\s(]+[A-Z]/) || code.match?(/[a-z_@]\w*\.send\(\s*:(include|prepend)\b/)
      out << ["refused", "include/prepend on a class held in a variable (the ancestor chain is fixed at compile time)"]
    end
    if code.match?(/[a-z_@]\w*\.extend[\s(]+[A-Z]/)
      out << ["check", "extend on an object: compiled when Spinel traces the object to one `.new` (or in an `included` hook); refused otherwise"]
    end
    if code.match?(/define_method\s*\(?\s*[^\s:"'(]/) || raw.match?(/define_method\s*\(?\s*"[^"]*#\{/)
      out << ["check", "define_method with a computed name: compiled for a loop over a literal list or constant table, or a class macro called with literals; refused otherwise"]
    end
    if code.match?(/(\A|[.\s(])(send|__send__|public_send)\s*\(?\s*[^\s:"'()]/)
      out << ["check", "send with a computed name: compiles; a name the program never spells raises NoMethodError"]
    end
    if (rq = raw.match(/(\A|[^\w.:@$])(require|require_relative)\b\s*\(?\s*(.*)\z/))
      arg = rq[3].to_s
      next_ch = arg[0].to_s
      if !arg.empty? && next_ch != "=" && next_ch != "?" && next_ch != ")" && (!arg.match?(/\A["']/) || arg.match?(/\A"[^"]*#\{/))
        out << ["check", "#{rq[2]} of a path computed at run time: only files compiled in can load (LoadError otherwise); require the file literally"]
      end
      if arg.match?(/\A["'](objspace|ripper|coverage|continuation|tracer)["']/)
        out << ["refused", "require of a CRuby C library Spinel does not provide"]
      end
    end
    if (al = raw.match(/(\A|[^\w.:@$])autoload\s*\(?\s*[^,]+,\s*(.*)\z/))
      arg = al[2].to_s
      if !arg.match?(/\A["']/) || arg.match?(/\A"[^"]*#\{/)
        out << ["check", "autoload of a path computed at run time: only files compiled in can load (LoadError otherwise)"]
      end
    end
    if code.match?(/(\A|[^\w.:@$])(Kernel\.)?load\s*\(?\s*(File\.|__dir__)/) || raw.match?(/(\A|[^\w.:@$])load\s*\(?\s*"[^"]*\.rb"/)
      out << ["check", "Kernel#load of a file at run time: only files compiled in can load"]
    end
    if code.match?(/File\.(read|binread|readlines|foreach|open)\b.*(__dir__|__FILE__)/) || code.match?(/(__dir__|__FILE__).*File\.(read|binread|readlines|foreach|open)\b/)
      out << ["check", "reads a file beside the gem at run time: works only where the gem is installed"]
    end
    out
  end

  # Scans the gems' reachable Ruby; findings go to the owning gem.
  #: (Array[FacetCLI::GemFound], Array[String]) -> void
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
      n = 0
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
        elsif def_indent >= 0 && indent <= def_indent && code.strip.match?(/\Aend\b/)
          def_indent = -1
        elsif def_indent >= 0 && code.match?(/define_method\s*\(?\s*[:"']/)
          owner.checks << "#{rel}:#{n}  define_method in a method body: refused when its block reads the method's locals and a subclass (or another object) may run it"
        end
        gems_line_findings(code).each do |fd|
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
  #: (FacetCLI::GemFound) -> String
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
  #: (FacetCLI::GemFound) -> String
  def self.gems_autorequire(g)
    return "" if g.autoreq == "-" || g.wanted_by != "Gemfile"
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

  #: (FacetCLI::GemFound) -> bool
  def self.gems_blocked?(g)
    !g.cext.empty? || !g.refused.empty?
  end

  # Prints the report of a check; answers whether nothing is refused or missing.
  #: (Array[FacetCLI::GemFound], Array[String], Array[String], bool) -> bool
  def self.gems_report(found, errors, notes, verbose)
    ok = errors.empty?
    found.each do |g|
      label = g.bundled ? "#{g.name} (Spinel)" : "#{g.name} #{g.version}"
      grp = g.groups == "default" ? "" : " [#{g.groups}]"
      via = g.wanted_by == "Gemfile" ? "" : " (for #{g.wanted_by})"
      alt = GEM_ALTERNATIVES[g.name].to_s
      if g.bundled
        say "  ok       #{label}#{grp}#{via}: Spinel's own library; `require \"#{g.name.gsub("-", "/")}\"` resolves without the gem"
        say "           note: #{alt}" unless alt.empty?
        next
      end
      where = g.origin == "RubyGems" ? g.dir : g.dir.delete_prefix(Dir.pwd + "/")
      if !g.cext.empty?
        ok = false
        say "  REFUSED  #{label}#{grp}#{via}: a C extension -- #{g.cext}. Spinel compiles Ruby, not CRuby C extensions."
        say "           #{alt.empty? ? "No built-in Facet alternative; look for a pure-Ruby gem, or bind the C library with Spinel's FFI (docs/FFI.md in Spinel)." : "Built in: " + alt}"
        next
      end
      status = g.refused.empty? ? "ok     " : "REFUSED"
      ok = false unless g.refused.empty?
      counts = g.refused.empty? && g.checks.empty? ? "" : " -- #{g.refused.length} refused, #{g.checks.length} to check"
      say "  #{status}  #{label}#{grp}#{via}: #{where} (#{g.files} file#{g.files == 1 ? "" : "s"} scanned)#{counts}"
      say "           note: Facet already does this job -- #{alt}" unless alt.empty?
      limit = verbose ? 100000 : 6
      g.refused.each_with_index do |r, k|
        say "           refused  #{r}" if k < limit
      end
      say "           ... #{g.refused.length - limit} more refused (facet gems:check --verbose)" if g.refused.length > limit
      g.checks.each_with_index do |c, k|
        say "           check    #{c}" if k < limit
      end
      say "           ... #{g.checks.length - limit} more to check (facet gems:check --verbose)" if g.checks.length > limit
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

  # `facet gems:check [--verbose]`: every group of the Gemfile. Exits 1
  # when a gem is refused or missing.
  #: (Array[String]) -> void
  def self.gems_check_command(args)
    root = Dir.pwd
    gemfile = File.join(root, "Gemfile")
    die("no Gemfile here (see docs/tooling.md#gems)") unless File.exist?(gemfile)
    decls = gems_parse_gemfile(File.read(gemfile), root)
    errors = [""].first(0)
    notes = [""].first(0)
    found = gems_resolve(root, decls, ["*"], errors, notes)
    gems_scan(found, gems_app_sources(root))
    n = decls.count { |d| !d.name.empty? }
    dev = decls.count { |d| !d.name.empty? && !d.groups.include?("default") }
    deps = found.count { |g| g.wanted_by != "Gemfile" }
    say "Gemfile: #{n} gem#{n == 1 ? "" : "s"}, #{deps} dependenc#{deps == 1 ? "y" : "ies"}#{dev > 0 ? "; #{dev} only in other groups (development, test): not compiled into the release binary" : ""}"
    ok = gems_report(found, errors, notes, args.include?("--verbose") || args.include?("-v"))
    if ok
      say "All gems can be compiled (as far as this check can tell: Spinel's own refusals name file:line)."
    else
      say "Some gems cannot be compiled into the binary (above). `facet build` stops on these; FACET_GEMS_FORCE=1 tries anyway."
      exit(1)
    end
  end

  # Called by build / build_single: resolves the Gemfile in root for the
  # build's groups, runs the check (stopping the build on a refusal unless
  # FACET_GEMS_FORCE=1), sets the -I roots, and answers the manifest lines
  # (the default group's requires; $LOAD_PATH lines for the interpreter).
  # mode: "app", "test", "runner". A release build takes the default and
  # :production groups, a development build :development, `facet test` :test too.
  #: (String, String, bool, bool) -> String
  def self.gems_prepare(root, mode, dev, compile)
    $facet_cli_gem_dirs = [""].first(0)
    gemfile = File.join(root, "Gemfile")
    return "" unless File.exist?(gemfile)
    groups = ["default"]
    groups << "production" if mode == "app" && !dev
    groups << "development" if dev || mode != "app"
    groups << "test" if mode == "test"
    decls = gems_parse_gemfile(File.read(gemfile), root)
    errors = [""].first(0)
    notes = [""].first(0)
    found = gems_resolve(root, decls, groups, errors, notes)
    gems_scan(found, gems_app_sources(root))
    blocked = !errors.empty? || found.any? { |g| gems_blocked?(g) }
    if blocked
      say "        gems  the Gemfile's gems (#{groups.join(", ")}) cannot all be compiled:"
      gems_report(found, errors, notes, false)
      if ENV["FACET_GEMS_FORCE"] == "1"
        say "        gems  FACET_GEMS_FORCE=1: compiling anyway"
      else
        die("gems refused (above); fix the Gemfile, or FACET_GEMS_FORCE=1 to let Spinel try (`facet gems:check --verbose` for every finding)")
      end
    end
    lines = +"# gems (Gemfile, groups: #{groups.join(", ")})\n"
    names = [""].first(0)
    found.each do |g|
      next if g.dir.empty? && !g.bundled
      names << (g.bundled ? g.name : "#{g.name} #{g.version}")
      next if g.bundled
      g.require_paths.each do |p|
        d = File.join(g.dir, p)
        next unless Dir.exist?(d)
        $facet_cli_gem_dirs << d unless $facet_cli_gem_dirs.include?(d)
        lines << "$LOAD_PATH.unshift(#{d.dump})\n" unless compile
      end
      unless g.checks.empty?
        say "     warning  #{g.name}: #{g.checks.length} construct#{g.checks.length == 1 ? "" : "s"} Spinel may not follow (facet gems:check)"
      end
    end
    found.each do |g|
      r = gems_autorequire(g)
      lines << "require #{r.dump}\n" unless r.empty?
    end
    say "        gems  #{names.join(", ")}" unless names.empty?
    lines
  end
end
