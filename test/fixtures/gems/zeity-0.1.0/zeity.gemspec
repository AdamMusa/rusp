# A gem loaded by a Zeitwerk loader (test/gems_feature_test.rb): rusp
# build requires its files at the loader's setup.
Gem::Specification.new do |spec|
  spec.name = "zeity"
  spec.version = "0.1.0"
  spec.summary = "A Zeitwerk loader"
  spec.files = Dir["lib/**/*.rb"]
  spec.require_paths = ["lib"]
  spec.add_dependency "zeitwerk", "~> 2.6"
end
