# The example first-party gem: an app's `gem "facet-hello"` resolves it from
# the Facet checkout (FACET_HOME/gems/facet-hello), no network. It proves the
# path the split-out features (facet-admin, facet-s3, ...) will take.
Gem::Specification.new do |spec|
  spec.name = "facet-hello"
  spec.version = "0.1.0"
  spec.summary = "Example first-party Facet gem"
  spec.authors = ["Facet"]
  spec.license = "MIT"
  spec.files = Dir["lib/**/*.rb"]
  spec.require_paths = ["lib"]
end
