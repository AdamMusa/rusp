# A gem with its own settings on the application's configuration
# (test/gems_feature_test.rb): config.configy = ActiveSupport::OrderedOptions.new.
Gem::Specification.new do |spec|
  spec.name = "configy"
  spec.version = "0.1.0"
  spec.summary = "Settings by method"
  spec.files = Dir["lib/**/*.rb"]
  spec.require_paths = ["lib"]
  spec.add_dependency "railties", ">= 7.0"
end
