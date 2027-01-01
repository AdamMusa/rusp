# Settings for every environment. config/environments/<env>.rb override
# them and environment variables override both; `bin/rusp config` shows
# where each value came from. Code that sets things up (feature flags,
# services) goes in config/initializers/*.rb.
module App
  class Application < Rusp::Application
    # config.time_zone = "UTC"
    # config.hosts << "app.example.com"
    # config.log_level = :info
  end
end
