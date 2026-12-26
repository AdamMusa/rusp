# rusp_sqlite: SQLite database adapter for Rusp (the vendored SQLite, linked into the binary). A first-party gem: an integration directory (integration.rusp)
# with this gemspec, versioned with rusp itself. `gem "rusp_sqlite"` in an app's Gemfile
# resolves it from the Rusp checkout; script/release_gem.rb builds it into pkg/.
rusp_version = File.read(File.expand_path("../../lib/rusp.rb", __dir__))[/^\s*VERSION = "([^"]+)"/, 1]

Gem::Specification.new do |spec|
  spec.name = "rusp_sqlite"
  spec.version = rusp_version
  spec.summary = "SQLite database adapter for Rusp (the vendored SQLite, linked into the binary)"
  spec.description = "Rusp's SQLite adapter, compiled into a Rusp app's binary when its Gemfile names this gem."
  spec.authors = ["Rusp"]
  spec.license = "MIT"
  spec.files = Dir["integration.rusp", "README.md", "*.rb", "lib/**/*.rb"]
  spec.require_paths = ["."]
  spec.add_dependency "rusp", "= #{rusp_version}"
end
