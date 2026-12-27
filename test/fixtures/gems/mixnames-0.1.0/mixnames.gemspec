# Lines Rusp's source scan used to refuse that are method calls or mixins
# Spinel places (test/gems_feature_test.rb).
Gem::Specification.new do |spec|
  spec.name = "mixnames"
  spec.version = "0.1.0"
  spec.summary = "Methods named like mixins"
  spec.files = Dir["lib/**/*.rb"]
  spec.require_paths = ["lib"]
end
