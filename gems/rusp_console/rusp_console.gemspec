# rusp_console: rusp console: IRB with the app's models on Spinel's interpreter (Fluxpinel). A first-party development gem: an integration directory
# (integration.rusp) with this gemspec, versioned with rusp itself. `gem "rusp_console"`
# in the Gemfile's development group turns it on; it is never part of a release
# build. script/release_gem.rb builds it into pkg/.
rusp_version = File.read(File.expand_path("../../lib/rusp.rb", __dir__))[/^\s*VERSION = "([^"]+)"/, 1]

Gem::Specification.new do |spec|
  spec.name = "rusp_console"
  spec.version = rusp_version
  spec.summary = "rusp console: IRB with the app's models on Spinel's interpreter (Fluxpinel)"
  spec.description = "Rusp's console, for `rusp console` in development: IRB against the app's models on Fluxpinel."
  spec.authors = ["Rusp"]
  spec.license = "MIT"
  spec.files = Dir["integration.rusp", "README.md", "*.rb", "lib/**/*.rb"]
  spec.require_paths = ["."]
  spec.add_dependency "rusp", "= #{rusp_version}"
end
