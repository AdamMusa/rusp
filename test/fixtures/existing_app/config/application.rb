require_relative "boot"

require "rails/all"

Bundler.require(*Rails.groups)

module Shop
  class Application < Rails::Application
    config.load_defaults 8.0
    config.autoload_lib(ignore: %w[assets tasks])
    config.time_zone = "UTC"
    config.action_mailer.default_url_options = {
      host: "shop.example.com"
    }
    config.generators do |g|
      g.test_framework :minitest
    end
  end
end

SHOP_BOOTED_AFTER_RUSP = Rusp.env.name
