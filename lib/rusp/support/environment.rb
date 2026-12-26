# The environment (RUSP_ENV) and .env; the settings object of the config
# files (Rusp.configure) is rusp/support/configuration.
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
  # (a String => String table from the start, so the response headers it
  # is copied into stay typed)
  PUBLIC_FILE_HEADERS = { "" => "" }
  PUBLIC_FILE_HEADERS.clear

  # The class config/application.rb's Application inherits (its settings
  # object, config and configure, is rusp/support/configuration, compiled
  # in only for apps whose config files set something).
  class Application
  end

  # `bin/<app> config` (rusp/support/configuration, loaded by apps with
  # config files, redefines it with every setting and its source).
  def self.print_configuration
    puts "environment: #{Rusp.env.name}"
    nil
  end
end
