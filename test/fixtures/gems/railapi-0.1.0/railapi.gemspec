# A gem written against Rails' API (test/gems_feature_test.rb): Object#try,
# helper, request.headers[...] and a configuration-named superclass.
Gem::Specification.new do |spec|
  spec.name = "railapi"
  spec.version = "0.1.0"
  spec.summary = "Rails API shapes"
  spec.files = Dir["lib/**/*.rb"]
  spec.require_paths = ["lib"]
  spec.add_dependency "railties", ">= 7.0"
end
