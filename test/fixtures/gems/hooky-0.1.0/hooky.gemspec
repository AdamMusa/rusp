# A gem whose load hook mixes a module into the controller base
# (test/gems_feature_test.rb): rusp build places the mixin.
Gem::Specification.new do |spec|
  spec.name = "hooky"
  spec.version = "0.1.0"
  spec.summary = "An on_load hook that includes a module"
  spec.files = Dir["lib/**/*.rb"]
  spec.require_paths = ["lib"]
  spec.add_dependency "railties", ">= 7.0"
end
