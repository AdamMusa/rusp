# The release binary (RUSP_ENV=production, also when RUSP_ENV is unset).
# Environment variables set on the server win over these.
Rusp.configure do |config|
  config.log_level = :info
  config.public_file_server.headers = { "X-Served-By" => "rusp-spa" }
  config.action_mailer.default_url_options = { host: "spa.example.com" }
end
