# The environment (RUSP_ENV), .env, and per-environment configuration.
#
#   Rusp.env                      # "production"
#   Rusp.env.production?          # also development?, test?, is?(:staging)
#
#   # config/environments/production.rb (compiled into the binary; the file
#   # of the environment the binary boots in runs, before Rusp loads)
#   Rusp.configure do |config|
#     config.log_level = :info
#     config.hosts = ["example.com", ".example.com"]
#     config.force_ssl = true
#     config.action_mailer.delivery_method = :smtp
#     config.action_mailer.default_url_options = { host: "example.com" }
#   end
#
# Every setting is one of Rusp's existing knobs, almost all of them
# environment variables (config.log_level is RUSP_LOG_LEVEL, config.hosts
# RUSP_HOSTS, ...). A setting fills its variable only when the variable
# is not set, so the precedence is: environment variables (and, in
# development, .env) > config/environments/<env>.rb > Rusp's defaults.
# `bin/<app> config` lists every setting with where its value came from.
#
# The environment: RUSP_ENV, else the build's default ($rusp_default_env,
# written by `rusp build`: "production" for a release build,
# "development" for `rusp server` / runner / db tasks, "test" for `rusp
# test`), else "development". The default is put into RUSP_ENV at boot,
# so everything that reads RUSP_ENV agrees.
$rusp_default_env = "" if $rusp_default_env.nil?
ENV["RUSP_ENV"] = $rusp_default_env if ENV["RUSP_ENV"].to_s.empty? && !$rusp_default_env.empty?

module Rusp
  # ---- .env ------------------------------------------------------------------------

  # KEY=value lines (optionally `export KEY=value`, quoted values, # comments)
  # into ENV, never overriding a variable that is already set.
  module DotEnv
    #: (String) -> Integer
    def self.load(path)
      return 0 unless File.exist?(path)
      n = 0
      File.read(path).each_line do |raw|
        line = raw.strip
        next if line.empty? || line.start_with?("#")
        line = line.delete_prefix("export ").strip
        eq = line.index("=")
        next if eq.nil?
        k = line[0, eq].to_s.strip
        next unless k.match?(/\A[A-Za-z_][A-Za-z0-9_]*\z/)
        v = line[(eq + 1)..].to_s.strip
        if v.length >= 2 && v.start_with?("\"") && v.end_with?("\"")
          v = v[1, v.length - 2].to_s.gsub("\\n", "\n").gsub("\\\"", "\"")
        elsif v.length >= 2 && v.start_with?("'") && v.end_with?("'")
          v = v[1, v.length - 2].to_s
        else
          v = v.sub(/\s+#.*\z/, "")
        end
        next if ENV.key?(k)
        ENV[k] = v
        n += 1
      end
      n
    end
  end
end

# Development (and an unset RUSP_ENV) reads .env from the working
# directory before anything reads the environment -- before the
# environment's config file too, so .env beats it as a real variable
# would. Production never does.
if ENV["RUSP_DOTENV"] != "0" && (ENV["RUSP_ENV"].to_s.empty? || ENV["RUSP_ENV"] == "development")
  Rusp::DotEnv.load(".env")
end

module Rusp
  # Rusp.env: the environment's name, with a predicate per standard environment.
  class EnvironmentName
    def initialize(name)
      @name = name
    end

    def name
      @name
    end

    def to_s
      @name
    end

    def inspect
      @name.inspect
    end

    def production?
      @name == "production"
    end

    def development?
      @name == "development"
    end

    def test?
      @name == "test"
    end

    # Rusp.env.is?(:staging) (other environments have no predicate of their own)
    def is?(name)
      @name == name.to_s
    end

    def ==(other)
      @name == other.to_s
    end
  end

  #: () -> Rusp::EnvironmentName
  def self.env
    e = ENV["RUSP_ENV"].to_s
    e = $rusp_default_env if e.empty?
    e = "development" if e.empty?
    EnvironmentName.new(e)
  end

  # Headers added to every embedded file's response
  # (config.public_file_server.headers).
  PUBLIC_FILE_HEADERS = {}

  # config/storage.yml's services (rusp build writes a Rusp.storage_yml
  # line per service): name, kind, and the knobs of its settings.
  STORAGE_YML_NAMES = [""]
  STORAGE_YML_NAMES.pop
  STORAGE_YML_KINDS = [""]
  STORAGE_YML_KINDS.pop
  STORAGE_YML_VARS = [[""]]
  STORAGE_YML_VARS.pop
  STORAGE_YML_VALUES = [[""]]
  STORAGE_YML_VALUES.pop

  #: (String, String, Array[String], Array[String]) -> void
  def self.storage_yml(name, kind, vars, values)
    STORAGE_YML_NAMES << name
    STORAGE_YML_KINDS << kind
    STORAGE_YML_VARS << vars
    STORAGE_YML_VALUES << values
  end

  # What `bin/<app> config` prints: each setting, its variable, value and source.
  CONFIG_SETTINGS = [""]
  CONFIG_SETTINGS.pop
  CONFIG_VARIABLES = [""]
  CONFIG_VARIABLES.pop
  CONFIG_VALUES = [""]
  CONFIG_VALUES.pop
  CONFIG_SOURCES = [""]
  CONFIG_SOURCES.pop
  # Variables a config file set (a later setting of the same knob replaces them).
  CONFIG_OWNED = [""]
  CONFIG_OWNED.pop

  # The object Rusp.configure yields. Each writer maps to an existing knob.
  class Configuration
    # config.action_mailer
    class Mailer
      def initialize(c)
        @c = c
      end

      # :log (default), :smtp, :file, :test
      def delivery_method=(v)
        @c.knob("action_mailer.delivery_method", "RUSP_MAIL_DELIVERY", v.to_s)
      end

      # { address:, port:, user_name:, password:, tls: "auto"|"starttls"|"tls"|"off" }
      def smtp_settings=(h)
        h.each do |k, v|
          case k.to_s
          when "address", "host" then @c.knob("action_mailer.smtp_settings.address", "SMTP_HOST", v.to_s)
          when "port" then @c.knob("action_mailer.smtp_settings.port", "SMTP_PORT", v.to_s)
          when "user_name", "user" then @c.knob("action_mailer.smtp_settings.user_name", "SMTP_USER", v.to_s)
          when "password" then @c.knob("action_mailer.smtp_settings.password", "SMTP_PASSWORD", v.to_s)
          when "tls", "enable_starttls_auto" then @c.knob("action_mailer.smtp_settings.tls", "SMTP_TLS", v == true ? "starttls" : (v == false ? "off" : v.to_s))
          else raise ArgumentError, "unknown smtp setting #{k} (address, port, user_name, password, tls)"
          end
        end
      end

      # { host: "example.com" } -- the host of URLs in mail (and outside requests)
      def default_url_options=(h)
        h.each do |k, v|
          if k.to_s == "host"
            @c.knob("action_mailer.default_url_options.host", "RUSP_MAIL_HOST", v.to_s)
            @c.knob("default_url_options.host", "RUSP_HOST", v.to_s)
          end
        end
      end

      def show_previews=(v)
        @c.knob("action_mailer.show_previews", "RUSP_MAIL_PREVIEWS", v ? "1" : "0")
      end
    end

    # config.active_storage
    class Storage
      def initialize(c)
        @c = c
      end

      # :disk, :s3, :gcs, :azure, or a service config/storage.yml names
      # (its kind and settings: root, bucket, region, ... become their knobs)
      def service=(v)
        name = v.to_s
        i = STORAGE_YML_NAMES.index(name)
        if i
          @c.knob("active_storage.service", "RUSP_STORAGE_SERVICE", STORAGE_YML_KINDS[i])
          vars = STORAGE_YML_VARS[i]
          vals = STORAGE_YML_VALUES[i]
          j = 0
          while j < vars.size
            @c.knob("storage.yml #{name}.#{vars[j]}", vars[j], vals[j])
            j += 1
          end
          return
        end
        name = "disk" if name == "local" || name == "test"
        @c.knob("active_storage.service", "RUSP_STORAGE_SERVICE", name)
      end

      def root=(v)
        @c.knob("active_storage.root", "RUSP_STORAGE_PATH", v.to_s)
      end
    end

    # config.public_file_server
    class PublicFiles
      def initialize(c)
        @c = c
      end

      # { "Cache-Control" => "public, max-age=3600" }: added to every embedded file
      def headers=(h)
        h.each do |k, v|
          name = k.to_s.split("-").map(&:capitalize).join("-") # cache-control -> Cache-Control
          PUBLIC_FILE_HEADERS[name] = v.to_s
          @c.note("public_file_server.headers[#{k}]", "", v.to_s, "config file")
        end
      end
    end

    attr_reader :action_mailer, :active_storage, :public_file_server

    def initialize(source)
      @source = source
      @action_mailer = Mailer.new(self)
      @active_storage = Storage.new(self)
      @public_file_server = PublicFiles.new(self)
      @hosts = [""]
      @hosts.pop
    end

    # Sets the variable unless the environment already has it, and records
    # where the value came from.
    #: (String, String, String) -> void
    def knob(setting, var, value)
      if ENV[var].to_s.empty? || CONFIG_OWNED.include?(var)
        ENV[var] = value
        CONFIG_OWNED << var unless CONFIG_OWNED.include?(var)
        note(setting, var, value, @source)
      else
        note(setting, var, ENV[var].to_s, "environment variable")
      end
    end

    #: (String, String, String, String) -> void
    def note(setting, var, value, source)
      i = CONFIG_SETTINGS.index(setting)
      if i
        CONFIG_VALUES[i] = value
        CONFIG_SOURCES[i] = source
        return
      end
      CONFIG_SETTINGS << setting
      CONFIG_VARIABLES << var
      CONFIG_VALUES << value
      CONFIG_SOURCES << source
    end

    # Any other knob by its variable: config.set("RUSP_MAX_BODY_BYTES", 16_000_000)
    def set(var, value)
      knob(var.to_s, var.to_s, value.to_s)
    end

    # :debug, :info, :warn, :error
    def log_level=(v)
      knob("log_level", "RUSP_LOG_LEVEL", v.to_s)
    end

    # :json or :text
    def log_format=(v)
      knob("log_format", "RUSP_LOG_FORMAT", v.to_s)
    end

    # a log line per request (on in development)
    def log_requests=(v)
      knob("log_requests", "RUSP_LOG", v ? "1" : "0")
    end

    def log_sql=(v)
      knob("log_sql", "RUSP_LOG_SQL", v ? "1" : "0")
    end

    # exception, message and backtrace in error pages (on in development)
    def show_exceptions=(v)
      knob("show_exceptions", "RUSP_SHOW_EXCEPTIONS", v ? "1" : "0")
    end

    def consider_all_requests_local=(v)
      self.show_exceptions = v
    end

    # Hosts the app answers (Host header): "example.com", ".example.com"
    # (and its subdomains). config.hosts << "x" works too.
    def hosts=(list)
      @hosts.clear
      list.each { |h| @hosts << h.to_s }
    end

    def hosts
      @hosts
    end

    #: () -> void
    def commit_hosts
      knob("hosts", "RUSP_HOSTS", @hosts.join(",")) unless @hosts.empty?
    end

    # Strict-Transport-Security and Secure cookies (TLS ends at your proxy)
    def force_ssl=(v)
      knob("force_ssl", "RUSP_FORCE_SSL", v ? "1" : "0")
    end

    # trust X-Forwarded-For / -Proto from the proxy in front
    def trust_proxy=(v)
      knob("trust_proxy", "RUSP_TRUST_PROXY", v ? "1" : "0")
    end

    # TLS ends at a proxy that sets X-Forwarded-Proto
    def assume_ssl=(v)
      self.trust_proxy = v
    end

    def proxy_hops=(n)
      knob("proxy_hops", "RUSP_PROXY_HOPS", n.to_s)
    end

    # :memory (per process, the default) or :sqlite (shared by all processes)
    def cache_store=(v)
      s = v.to_s
      s = "memory" if s == "memory_store" || s == "null_store" || s == "file_store"
      s = "sqlite" if s == "solid_cache_store"
      s = "redis" if s == "redis_cache_store"
      knob("cache_store", "RUSP_CACHE_STORE", s)
    end

    # Prefix of asset URLs in tags: "https://cdn.example.com"
    def asset_host=(v)
      knob("asset_host", "RUSP_ASSET_HOST", v.to_s)
    end

    def port=(v)
      knob("port", "PORT", v.to_s)
    end

    def bind=(v)
      knob("bind", "HOST", v.to_s)
    end

    def workers=(v)
      knob("workers", "RUSP_WORKERS", v.to_s)
    end

    def threads=(v)
      knob("threads", "RUSP_THREADS", v.to_s)
    end

    # "UTC" (as the rule UTC0, which needs no zone file) or a zone name.
    # TZ the runtime filled in from the machine's zone does not count as set.
    def time_zone=(v)
      z = v.to_s
      z = "UTC0" if z == "UTC" || z == "Etc/UTC"
      if ENV["RUSP_TZ_FROM_SYSTEM"] == "1"
        ENV.delete("TZ")
        ENV.delete("RUSP_TZ_FROM_SYSTEM")
      end
      knob("time_zone", "TZ", z)
    end

    def database_path=(v)
      knob("database_path", "DATABASE_PATH", v.to_s)
    end

    def database_url=(v)
      knob("database_url", "DATABASE_URL", v.to_s)
    end

    # pending migrations at boot (on by default)
    def migrate_on_boot=(v)
      knob("migrate_on_boot", "RUSP_MIGRATE", v ? "1" : "0")
    end

    def session_secure=(v)
      knob("session_secure", "RUSP_SESSION_SECURE", v ? "1" : "0")
    end

    # seconds of inactivity before the session expires
    def session_expire_after=(v)
      knob("session_expire_after", "RUSP_SESSION_EXPIRE_AFTER", v.to_i.to_s)
    end

    def security_headers=(v)
      knob("security_headers", "RUSP_SECURITY_HEADERS", v ? "1" : "0")
    end

    # run jobs inline, in the request (tests, small apps)
    def jobs_inline=(v)
      knob("jobs_inline", "RUSP_JOBS_EAGER", v ? "1" : "0")
    end

    def cable_origins=(list)
      knob("cable_origins", "RUSP_CABLE_ORIGINS", list.map(&:to_s).join(","))
    end
  end

  # config/application.rb:
  #
  #   module Blog
  #     class Application < Rusp::Application
  #       config.time_zone = "UTC"     # shared by every environment
  #     end
  #   end
  #
  # `rusp build` moves the class body's `config.*` lines into the boot
  # prelude, ahead of config/environments/<env>.rb (which can override
  # them); the class itself is then empty. Code that runs later can still
  # reach the settings object as Rusp::Application.config.
  class Application
    $rusp_app_config = nil

    def self.config
      c = $rusp_app_config
      return c if c
      c = Configuration.new("config/application.rb")
      $rusp_app_config = c
      c
    end

    def self.configure
      c = Application.config
      yield c
      c.commit_hosts
      nil
    end
  end

  # Rusp.configure do |config| ... end (config/environments/<env>.rb)
  def self.configure
    c = Configuration.new("config/environments/#{Rusp.env.name}.rb")
    yield c
    c.commit_hosts # config.hosts << "x" after the block's assignments
    nil
  end

  # `bin/<app> config`: the settings the config files and the environment
  # gave, and where each value came from.
  def self.print_configuration
    puts "environment: #{Rusp.env.name}"
    i = 0
    while i < CONFIG_SETTINGS.size
      v = CONFIG_VARIABLES[i].match?(/PASSWORD|SECRET|KEY/) ? "[filtered]" : CONFIG_VALUES[i]
      var = CONFIG_VARIABLES[i].empty? ? "" : " (#{CONFIG_VARIABLES[i]})"
      puts "#{CONFIG_SETTINGS[i]}#{var} = #{v}  -- #{CONFIG_SOURCES[i]}"
      i += 1
    end
    nil
  end
end
