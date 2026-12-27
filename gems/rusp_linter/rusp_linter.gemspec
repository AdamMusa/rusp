# rusp_linter: rusp lint: problems found before a compile (Spinel, security, Rusp conventions). A first-party development gem: an integration directory
# (integration.rusp) with this gemspec, versioned with rusp itself. `gem "rusp_linter"`
# in the Gemfile's development group turns it on; it is never part of a release
# build. script/release_gem.rb builds it into pkg/.
rusp_version = File.read(File.expand_path("../../lib/rusp.rb", __dir__))[/^\s*VERSION = "([^"]+)"/, 1]

Gem::Specification.new do |spec|
  spec.name = "rusp_linter"
  spec.version = rusp_version
  spec.summary = "rusp lint: problems found before a compile (Spinel, security, Rusp conventions)"
  spec.description = "`rusp lint` for Rusp apps: constructs Spinel cannot compile, shared-name pitfalls, security basics and Rusp conventions, with file:line and the fix."
  spec.authors = ["Rusp"]
  spec.license = "MIT"
  spec.files = Dir["integration.rusp", "README.md", "*.rb", "lib/**/*.rb"]
  spec.require_paths = ["."]
  spec.add_dependency "rusp", "= #{rusp_version}"
end
