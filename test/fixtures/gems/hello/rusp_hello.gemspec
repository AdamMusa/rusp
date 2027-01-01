# A first-party gem for the tests (test/gems_feature_test.rb): an
# integration directory (integration.rusp + its files) with this gemspec,
# never released. With test/fixtures/gems on RUSP_INTEGRATIONS_PATH, an
# app's `gem "rusp_hello"` resolves it, no network, and `rusp build` loads
# it through its manifest (cli/integrations.rb), as Rusp's own first-party
# gems in gems/ are.
Gem::Specification.new do |spec|
  spec.name = "rusp_hello"
  spec.version = "0.1.0"
  spec.summary = "Example first-party Rusp gem"
  spec.authors = ["Rusp"]
  spec.license = "MIT"
  spec.files = Dir["*.rb", "integration.rusp"]
  spec.require_paths = ["."]
end
