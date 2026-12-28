# A gem with a small C extension, compiled by Spinel's C-extension layer
# (test/gems_feature_test.rb).
Gem::Specification.new do |spec|
  spec.name = "needsgvl"
  spec.version = "0.1.0"
  spec.summary = "A C extension"
  spec.files = Dir["lib/**/*.rb"] + Dir["ext/**/*"]
  spec.require_paths = ["lib"]
  spec.extensions = ["ext/needsgvl/extconf.rb"]
end
