require "active_support/core_ext/integer/time"

Rails.application.configure do
  config.enable_reloading = false
  config.eager_load = true
  config.consider_all_requests_local = false
  config.public_file_server.headers = { "cache-control" => "public, max-age=#{1.year.to_i}" }
  config.active_storage.service = :local
  config.assume_ssl = true
  config.hosts = [
    "shop.example.com",     # the site
    "127.0.0.1"
  ]
  config.log_level = ENV.fetch("APP_LOG_LEVEL", "warn")
  config.cache_store = :solid_cache_store
  config.active_job.queue_adapter = :solid_queue
  config.action_mailer.raise_delivery_errors = false
end
