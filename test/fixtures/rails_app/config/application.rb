require_relative "boot"

require "rails/all"

# Require the gems listed in Gemfile, including any gems
# you've limited to :test, :development, or :production.
Bundler.require(*Rails.groups)

require_relative "../lib/middleware/notebook_stamp"

module Notebook
  class Application < Rails::Application
    # Initialize configuration defaults for originally generated Rails version.
    config.load_defaults 8.1

    # Please, add to the `ignore` list any other `lib` subdirectories that do
    # not contain `.rb` files, or that should not be reloaded or eager loaded.
    # Common ones are `templates`, `generators`, or `middleware`, for example.
    config.autoload_lib(ignore: %w[assets tasks middleware])

    config.middleware.use NotebookStamp
    config.middleware.insert_before ActionDispatch::Static, Rack::Deflater,
      if: ->(_env, _status, headers, _body) { headers["content-type"].to_s.start_with?("text/") }

    # Configuration for the application, engines, and railties goes here.
    #
    # These settings can be overridden in specific environments using the files
    # in config/environments, which are processed later.
    #
    config.time_zone = "UTC"
    config.autoload_paths << Rails.root.join("extras")

    # Each feature is a pack in packs/<name> with its own app code and routes.
    Dir[root.join("packs/*")].select { |path| File.directory?(path) }.sort.each do |pack|
      config.paths["app"] << File.join(pack, "app")
      config.paths["app/views"] << File.join(pack, "app/views")
      config.paths["config/routes.rb"] << File.join(pack, "config/routes.rb")
      config.paths["db/migrate"] << File.join(pack, "db/migrate")
    end
  end
end
