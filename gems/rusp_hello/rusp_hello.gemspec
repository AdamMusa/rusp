# The example first-party gem: gems/rusp_hello is an integration directory
# (integration.rusp + its files) with this gemspec. An app's
# `gem "rusp_hello"` resolves it from the Rusp checkout, no network, and
# `rusp build` loads it through its manifest (cli/integrations.rb), as the
# split-out features (rusp_admin, rusp_s3, ...) will be.
Gem::Specification.new do |spec|
  spec.name = "rusp_hello"
  spec.version = "0.1.0"
  spec.summary = "Example first-party Rusp gem"
  spec.authors = ["Rusp"]
  spec.license = "MIT"
  spec.files = Dir["*.rb", "integration.rusp"]
  spec.require_paths = ["."]
end
