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
    # an installed rusp (no gems/ beside it): the first-party gems the app's
    # Gemfile can name come from RubyGems (gem install rusp_pg, cli/gems.rb)
    gems_installed_first_party.each { |d| out << d } if !Dir.exist?(File.join(RUSP_HOME, "gems")) && File.exist?("Gemfile")
    out
  end

  # One manifest: [name, dir, summary, database ("yes"/"no"), adapter (the
  # config/database.yml family it serves, or "")], uses, needs, depends,
  # files ([file, regex source or ""]).
  class Integration
    attr_reader :name, :dir, :summary, :database, :adapter, :uses, :needs, :depends, :files, :provides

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
      @provides = [""]
      @provides.clear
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
        else
          RuspCLI.die("#{path}:#{i + 1}: cannot read `#{line}`")
        end
      end
    end

    def used_by?(src)
      @uses.any? { |re| src.match?(Regexp.new(re)) }
    end
  end

  #: () -> Array[RuspCLI::Integration]
  def self.integrations
    seen = {}
    out = []
    integration_dirs.each do |d|
      i = Integration.new(d)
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
    files = (Dir.glob("app/**/*.rb") + Dir.glob("config/**/*.rb")).sort
    files.map { |f| File.read(f).lines.reject { |l| l.lstrip.start_with?("#") }.join }.join("\n") + "\n" + config_detection_text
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
  def self.integrations_requires(m, lib, uses_db)
    src = app_source
    integrations_used(src).each do |i|
      next if i.database == "yes" && !uses_db
      next unless i.adapter.empty? # (database adapters: adapter_requires)
      integration_lines(m, lib, i, src)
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

  # Build hook (with the database setup, before build/database): the
  # integration whose `adapter` line names this config/database.yml family
  # (rusp_pg: postgresql, rusp_mysql: mysql2), from wherever the Gemfile's
  # gem resolves (gems/, vendor/gems, RubyGems: integration_dirs).
  def self.adapter_requires(m, lib, family)
    i = integrations.find { |x| x.adapter == family }
    die("config/database.yml uses #{family}, but gem \"#{gems_adapter_gem(family)}\" is not installed (gem install #{gems_adapter_gem(family)})") if i.nil?
    integration_lines(m, lib, i, app_source)
  end

  # `rusp integrations`: what is installed and what this app uses.
  def self.list_integrations
    used = File.exist?("config/routes.rb") ? integrations_used.map(&:name) : []
    integrations.each do |i|
      say i.name.ljust(16) + " " + i.summary + (used.include?(i.name) ? "  (used by this app)" : "") + gems_integration_note(i.name)
    end
  end
end
