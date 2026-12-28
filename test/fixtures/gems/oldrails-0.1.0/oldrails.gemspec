# A gem for test/gems_feature_test.rb built on the framework API (railties,
# activesupport): those resolve against what Rusp provides.
Gem::Specification.new do |spec|
  spec.name = "oldrails"
  spec.version = "0.1.0"
  spec.summary = "A Railtie, an on_load hook and a concern"
  spec.files = Dir["lib/**/*.rb"]
  spec.require_paths = ["lib"]
  spec.add_dependency "activesupport", "< 7"
end
