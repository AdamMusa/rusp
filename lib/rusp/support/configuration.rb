# The settings of config/application.rb and config/environments/*.rb
# (Rusp.configure, Rusp::Application.config): each writer fills one of
# Rusp's existing knobs, almost all of them environment variables, only
# when the environment has not set it. `rusp build` loads this file in the
# boot prelude, before Rusp, for apps that have such files (or storage.yml);
# an app without them compiles none of it. See docs/tooling.md,
# "Environments and configuration".
require_relative "environment"

module Rusp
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

  # config.filter_parameters, added to in place: `+=`, `<<` and concat.
  class FilterList
    def initialize(c)
      @c = c
    end

    def +(list)
      list.each { |x| @c.add_filter(x) }
      self
    end

    def <<(x)
      @c.add_filter(x)
      self
    end

    def concat(list)
      self + list
    end

    # The names, in order.
    def names
      @c.filters.dup
    end
  end

  # The app's directory (the working directory the binary runs in), as
  # Rails.root and config.root answer it: root.join("storage", "x") is a
  # path String, "#{config.root}/tmp" the directory.
  class AppRoot
    def join(*parts)
      File.join(Dir.pwd, *parts.map { |p| p.to_s })
    end

    def to_s
      Dir.pwd
    end
  end

  # The object Rusp.configure yields. Each writer maps to an existing knob.
  class Configuration
    # config.generators, as the migrations Rails generates read it (Action
    # Text's and Active Storage's: config.options[config.orm][:primary_key_type]).
    class Generators
      attr_accessor :orm, :options

      def initialize
        @orm = :active_record
        @options = { active_record: {} }
      end

      # config.generators do |g| ... end / config.generators.test_framework = ...: nothing to set
      def test_framework(*_a, **_o); nil; end
      def system_tests=(_v); nil; end
    end

    # config.root: the app's directory (a setting's value names it:
    # config.cache_store = :file_store, "#{config.root}/tmp/cache").
    def root
      AppRoot.new
    end

    def generators
      g = @rusp_generators
      return g if g
      g = Generators.new
      @rusp_generators = g
      g
    end

    # config.action_mailer
    class Mailer
      def initialize(c)
        @c = c
      end

      # :log (default), :smtp, :file, :test
      def delivery_method=(v)
        @c.knob("action_mailer.delivery_method", "RUSP_MAIL_DELIVERY", v.to_s)
      end

      # { address:, port:, user_name:, password:, domain:, tls: "auto"|"starttls"|"tls"|"off" },
      # and Rails' own keys: ssl/tls: true (TLS from the start),
      # enable_starttls: true (STARTTLS required), enable_starttls_auto
      # (STARTTLS when offered), authentication (Rusp authenticates with
      # AUTH PLAIN), openssl_verify_mode and the timeouts (accepted;
      # certificates are always checked)
      def smtp_settings=(h)
        h.each do |k, v|
          case k.to_s
          when "address", "host" then @c.knob("action_mailer.smtp_settings.address", "SMTP_HOST", v.to_s)
          when "port" then @c.knob("action_mailer.smtp_settings.port", "SMTP_PORT", v.to_s)
          when "user_name", "user" then @c.knob("action_mailer.smtp_settings.user_name", "SMTP_USER", v.to_s)
          when "password" then @c.knob("action_mailer.smtp_settings.password", "SMTP_PASSWORD", v.to_s)
          when "domain" then @c.knob("action_mailer.smtp_settings.domain", "SMTP_DOMAIN", v.to_s)
          when "tls", "ssl" then @c.knob("action_mailer.smtp_settings.tls", "SMTP_TLS", v == true ? "tls" : (v == false || v.nil? ? "auto" : v.to_s))
          when "enable_starttls" then @c.knob("action_mailer.smtp_settings.tls", "SMTP_TLS", v == true ? "starttls" : "auto") if v == true
          when "enable_starttls_auto" then @c.knob("action_mailer.smtp_settings.tls", "SMTP_TLS", v == false ? "off" : "auto") if v == false
          when "authentication", "openssl_verify_mode", "open_timeout", "read_timeout" then nil
          else raise ArgumentError, "unknown smtp setting #{k} (address, port, user_name, password, domain, tls)"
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
      @filters = [""]
      @filters.pop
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

    # SQL lines in color on a terminal (default; NO_COLOR turns it off too)
    def colorize_logging=(v)
      knob("colorize_logging", "RUSP_LOG_COLOR", v ? "1" : "0")
    end

    # Request parameters (and the columns bound in logged SQL) whose name
    # contains one of these are logged as [FILTERED]:
    #   config.filter_parameters += [:passw, :email, :secret, :token, :_key]
    # (A generated app's filter_parameter_logging.rb list is the default
    # while none is set.)
    def filter_parameters
      FilterList.new(self)
    end

    def filter_parameters=(v)
      return unless v.is_a?(Array) # (a FilterList: `+=` added to the list already)
      @filters.clear
      v.each { |x| add_filter(x) }
    end

    #: (untyped) -> void
    def add_filter(x)
      s = x.is_a?(Regexp) ? x.source : x.to_s
      @filters << s unless s.empty? || @filters.include?(s)
      knob("filter_parameters", "RUSP_FILTER_PARAMETERS", @filters.join(","))
    end

    def filters
      @filters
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

    # TLS terminated by the server itself (a build with it: RUSP_TLS=1, or
    # this setting in a config file): the certificate chain and key, PEM
    def tls_certificate=(path)
      knob("tls_certificate", "RUSP_TLS_CERT", path.to_s)
    end

    def tls_key=(path)
      knob("tls_key", "RUSP_TLS_KEY", path.to_s)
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

    # no boot without the credentials' key (config/master.key or the variable)
    def require_master_key=(v)
      knob("require_master_key", "RUSP_REQUIRE_MASTER_KEY", v ? "1" : "0")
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
