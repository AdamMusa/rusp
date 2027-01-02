# config.x: the app's own settings, set in a config file and read anywhere.
#
#   config.x.payments.currency = "EUR"           # config/application.rb, an environment, an initializer
#   config.x.signups_open = false
#   Rails.application.config.x.payments.currency # => "EUR" (Rusp::Application.config.x too)
#
# The settings are read and written by method. `rusp build` gives this
# class a reader and a writer for each name the app uses after config.x
# (cli/environments.rb, custom_settings_code): there is no method_missing,
# which would be a candidate of every call Spinel cannot type. A name with
# another after it (payments in config.x.payments.currency) reads a nested
# CustomSettings made on first use; an unset name reads nil. Every
# configuration object (Rusp.configure's, Rusp::Application.config) shares
# one store. `rusp build` loads this file after rusp/support/configuration
# only when the app uses config.x.
module Rusp
  class CustomSettings
    def initialize
      @h = {} #: Hash[String, untyped]
    end

    def [](key)
      @h[key.to_s]
    end

    def []=(key, value)
      @h[key.to_s] = value
    end

    def key?(key)
      @h.key?(key.to_s)
    end

    # The nested settings a name reads (config.x.payments), made on first use.
    #: (String) -> untyped
    def rusp_nested(key)
      v = @h[key]
      return v unless v.nil?
      s = CustomSettings.new
      @h[key] = s
      s
    end
  end

  $rusp_config_x = nil

  class Configuration
    # config.x: the one store of the app's own settings.
    def x
      s = $rusp_config_x
      return s if s
      s = CustomSettings.new
      $rusp_config_x = s
      s
    end
  end
end
