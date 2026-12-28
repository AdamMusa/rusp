# A gem that subscribes to the framework's instrumentation events, as
# log-shipping gems do (test/gems_feature_test.rb).
Gem::Specification.new do |spec|
  spec.name = "logsub"
  spec.version = "0.1.0"
  spec.summary = "Subscribes to process_action and sql events"
  spec.files = Dir["lib/**/*.rb"]
  spec.require_paths = ["lib"]
  spec.add_dependency "activesupport", ">= 7.0"
end
