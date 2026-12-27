# rusp_hot_reload: rusp server's reload on save, on Spinel's interpreter (Fluxpinel). A first-party development gem: an integration directory
# (integration.rusp) with this gemspec, versioned with rusp itself. `gem "rusp_hot_reload"`
# in the Gemfile's development group turns it on; it is never part of a release
# build. script/release_gem.rb builds it into pkg/.
rusp_version = File.read(File.expand_path("../../lib/rusp.rb", __dir__))[/^\s*VERSION = "([^"]+)"/, 1]

Gem::Specification.new do |spec|
  spec.name = "rusp_hot_reload"
  spec.version = rusp_version
  spec.summary = "rusp server's reload on save, on Spinel's interpreter (Fluxpinel)"
  spec.description = "Instant reload for `rusp server` in development: the app's Ruby runs on Fluxpinel and a save reloads it."
  spec.authors = ["Rusp"]
  spec.license = "MIT"
  spec.files = Dir["integration.rusp", "README.md", "*.rb", "lib/**/*.rb"]
  spec.require_paths = ["."]
  spec.add_dependency "rusp", "= #{rusp_version}"
end
