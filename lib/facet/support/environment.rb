# The environment (FACET_ENV), .env, and per-environment configuration.
#
#   Facet.env                      # "production"
#   Facet.env.production?          # also development?, test?, is?(:staging)
#
#   # config/environments/production.rb (compiled into the binary; the file
#   # of the environment the binary boots in runs, before Facet loads)
#   Facet.configure do |config|
#     config.log_level = :info
#     config.hosts = ["example.com", ".example.com"]
#     config.force_ssl = true
#     config.action_mailer.delivery_method = :smtp
#     config.action_mailer.default_url_options = { host: "example.com" }
#   end
#
# Every setting is one of Facet's existing knobs, almost all of them
# environment variables (config.log_level is FACET_LOG_LEVEL, config.hosts
# FACET_HOSTS, ...). A setting fills its variable only when the variable
# is not set, so the precedence is: environment variables (and, in
# development, .env) > config/environments/<env>.rb > Facet's defaults.
# `bin/<app> config` lists every setting with where its value came from.
#
# The environment: FACET_ENV, else the build's default ($facet_default_env,
# written by `facet build`: "production" for a release build,
# "development" for `facet server` / runner / db tasks, "test" for `facet
# test`), else "development". The default is put into FACET_ENV at boot,
# so everything that reads FACET_ENV agrees.
$facet_default_env = "" if $facet_default_env.nil?
ENV["FACET_ENV"] = $facet_default_env if ENV["FACET_ENV"].to_s.empty? && !$facet_default_env.empty?

module Facet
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

# Development (and an unset FACET_ENV) reads .env from the working
# directory before anything reads the environment -- before the
# environment's config file too, so .env beats it as a real variable
# would. Production never does.
if ENV["FACET_DOTENV"] != "0" && (ENV["FACET_ENV"].to_s.empty? || ENV["FACET_ENV"] == "development")
  Facet::DotEnv.load(".env")
end

module Facet
  # Facet.env: the environment's name, with Rails' predicates.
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

    # Facet.env.is?(:staging) (other environments have no predicate of their own)
    def is?(name)
      @name == name.to_s
    end

    def ==(other)
      @name == other.to_s
    end
  end

  #: () -> Facet::EnvironmentName
  def self.env
    e = ENV["FACET_ENV"].to_s
    e = $facet_default_env if e.empty?
    e = "development" if e.empty?
    EnvironmentName.new(e)
  end

  # Headers added to every embedded file's response
  # (config.public_file_server.headers).
  PUBLIC_FILE_HEADERS = {}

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

  # The object Facet.configure yields. Each writer maps to an existing knob.
  class Configuration
    # config.action_mailer
    class Mailer
      def initialize(c)
        @c = c
      end

      # :log (default), :smtp, :file, :test
      def delivery_method=(v)
        @c.knob("action_mailer.delivery_method", "FACET_MAIL_DELIVERY", v.to_s)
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
            @c.knob("action_mailer.default_url_options.host", "FACET_MAIL_HOST", v.to_s)
            @c.knob("default_url_options.host", "FACET_HOST", v.to_s)
          end
        end
      end

      def show_previews=(v)
        @c.knob("action_mailer.show_previews", "FACET_MAIL_PREVIEWS", v ? "1" : "0")
      end
    end

    # config.active_storage
    class Storage
      def initialize(c)
        @c = c
      end

      # :disk or :s3 (facet build compiles the S3 service in when a config file names it)
      def service=(v)
        @c.knob("active_storage.service", "FACET_STORAGE_SERVICE", v.to_s)
      end

      def root=(v)
        @c.knob("active_storage.root", "FACET_STORAGE_PATH", v.to_s)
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
          PUBLIC_FILE_HEADERS[k.to_s] = v.to_s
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

    # Any other knob by its variable: config.set("FACET_MAX_BODY_BYTES", 16_000_000)
    def set(var, value)
      knob(var.to_s, var.to_s, value.to_s)
    end

    # :debug, :info, :warn, :error
    def log_level=(v)
      knob("log_level", "FACET_LOG_LEVEL", v.to_s)
    end

    # :json or :text
    def log_format=(v)
      knob("log_format", "FACET_LOG_FORMAT", v.to_s)
    end

    # a log line per request (on in development)
    def log_requests=(v)
      knob("log_requests", "FACET_LOG", v ? "1" : "0")
    end

    def log_sql=(v)
      knob("log_sql", "FACET_LOG_SQL", v ? "1" : "0")
    end

    # exception, message and backtrace in error pages (on in development)
    def show_exceptions=(v)
      knob("show_exceptions", "FACET_SHOW_EXCEPTIONS", v ? "1" : "0")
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
      knob("hosts", "FACET_HOSTS", @hosts.join(",")) unless @hosts.empty?
    end

    # Strict-Transport-Security and Secure cookies (TLS ends at your proxy)
    def force_ssl=(v)
      knob("force_ssl", "FACET_FORCE_SSL", v ? "1" : "0")
    end

    # trust X-Forwarded-For / -Proto from the proxy in front
    def trust_proxy=(v)
      knob("trust_proxy", "FACET_TRUST_PROXY", v ? "1" : "0")
    end

    def proxy_hops=(n)
      knob("proxy_hops", "FACET_PROXY_HOPS", n.to_s)
    end

    # :memory (per process, the default) or :sqlite (shared by all processes)
    def cache_store=(v)
      s = v.to_s
      s = "memory" if s == "memory_store"
      knob("cache_store", "FACET_CACHE_STORE", s)
    end

    # Prefix of asset URLs in tags: "https://cdn.example.com"
    def asset_host=(v)
      knob("asset_host", "FACET_ASSET_HOST", v.to_s)
    end

    def port=(v)
      knob("port", "PORT", v.to_s)
    end

    def bind=(v)
      knob("bind", "HOST", v.to_s)
    end

    def workers=(v)
      knob("workers", "FACET_WORKERS", v.to_s)
    end

    def threads=(v)
      knob("threads", "FACET_THREADS", v.to_s)
    end

    def time_zone=(v)
      knob("time_zone", "TZ", v.to_s)
    end

    def database_path=(v)
      knob("database_path", "DATABASE_PATH", v.to_s)
    end

    def database_url=(v)
      knob("database_url", "DATABASE_URL", v.to_s)
    end

    # pending migrations at boot (on by default)
    def migrate_on_boot=(v)
      knob("migrate_on_boot", "FACET_MIGRATE", v ? "1" : "0")
    end

    def session_secure=(v)
      knob("session_secure", "FACET_SESSION_SECURE", v ? "1" : "0")
    end

    # seconds of inactivity before the session expires
    def session_expire_after=(v)
      knob("session_expire_after", "FACET_SESSION_EXPIRE_AFTER", v.to_i.to_s)
    end

    def security_headers=(v)
      knob("security_headers", "FACET_SECURITY_HEADERS", v ? "1" : "0")
    end

    # run jobs inline, in the request (tests, small apps)
    def jobs_inline=(v)
      knob("jobs_inline", "FACET_JOBS_EAGER", v ? "1" : "0")
    end

    def cable_origins=(list)
      knob("cable_origins", "FACET_CABLE_ORIGINS", list.map(&:to_s).join(","))
    end
  end

  # Facet.configure do |config| ... end (config/environments/<env>.rb)
  def self.configure
    c = Configuration.new("config/environments/#{Facet.env.name}.rb")
    yield c
    c.commit_hosts # config.hosts << "x" after the block's assignments
    nil
  end

  # `bin/<app> config`: the settings the config files and the environment
  # gave, and where each value came from.
  def self.print_configuration
    puts "environment: #{Facet.env.name}"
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
