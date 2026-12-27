# A C-extension gem for test/convert_feature_test.rb: rusp convert comments it out.
Gem::Specification.new do |spec|
  spec.name = "fastparse"
  spec.version = "0.1.0"
  spec.summary = "C extension fixture"
  spec.require_paths = ["lib"]
  spec.extensions = ["ext/fastparse/extconf.rb"]
end
