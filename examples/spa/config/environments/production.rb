# The release binary (FACET_ENV=production, also when FACET_ENV is unset).
# Environment variables set on the server win over these.
Facet.configure do |config|
  config.log_level = :info
  config.public_file_server.headers = { "X-Served-By" => "facet-spa" }
  config.action_mailer.default_url_options = { host: "spa.example.com" }
end
