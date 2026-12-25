# A tiny pure-Ruby gem for test/gems_feature_test.rb: compiles with Spinel.
Gem::Specification.new do |spec|
  spec.name = "shouty"
  spec.version = "1.2.0"
  spec.summary = "Shouts"
  spec.files = Dir["lib/**/*.rb"]
  spec.require_paths = ["lib"]
  spec.add_dependency "tinydep", ">= 0.2"
  spec.add_development_dependency "minitest"
end
