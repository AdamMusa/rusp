# A C-extension gem (named like the real one): refused, with Facet's alternative.
Gem::Specification.new do |spec|
  spec.name = "bcrypt"
  spec.version = "3.9.9"
  spec.summary = "C extension fixture"
  spec.require_paths = ["lib"]
  spec.extensions = ["ext/mri/extconf.rb"]
end
