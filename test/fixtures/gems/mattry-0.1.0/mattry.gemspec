# A gem with module attributes (test/gems_feature_test.rb): mattr_accessor / mattr_reader.
Gem::Specification.new do |spec|
  spec.name = "mattry"
  spec.version = "0.1.0"
  spec.summary = "Module attributes"
  spec.files = Dir["lib/**/*.rb"]
  spec.require_paths = ["lib"]
  spec.add_dependency "activesupport", ">= 7.0"
end
