# The example first-party gem: an app's `gem "rusp-hello"` resolves it from
# the Rusp checkout (RUSP_HOME/gems/rusp-hello), no network. It proves the
# path the split-out features (rusp-admin, rusp-s3, ...) will take.
Gem::Specification.new do |spec|
  spec.name = "rusp-hello"
  spec.version = "0.1.0"
  spec.summary = "Example first-party Rusp gem"
  spec.authors = ["Rusp"]
  spec.license = "MIT"
  spec.files = Dir["lib/**/*.rb"]
  spec.require_paths = ["lib"]
end
