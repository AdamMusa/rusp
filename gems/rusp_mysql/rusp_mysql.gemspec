# rusp_mysql: MySQL and MariaDB database adapter for Rusp (its own client). A first-party gem: an integration directory (integration.rusp)
# with this gemspec, versioned with rusp itself. `gem "rusp_mysql"` in an app's Gemfile
# resolves it from the Rusp checkout; script/release_gem.rb builds it into pkg/.
rusp_version = File.read(File.expand_path("../../lib/rusp.rb", __dir__))[/^\s*VERSION = "([^"]+)"/, 1]

Gem::Specification.new do |spec|
  spec.name = "rusp_mysql"
  spec.version = rusp_version
  spec.summary = "MySQL and MariaDB database adapter for Rusp (its own client)"
  spec.description = "Rusp's MySQL adapter, compiled into a Rusp app's binary when its Gemfile names this gem."
  spec.authors = ["Rusp"]
  spec.license = "MIT"
  spec.files = Dir["integration.rusp", "README.md", "*.rb", "lib/**/*.rb"]
  spec.require_paths = ["."]
  spec.add_dependency "rusp", "= #{rusp_version}"
end
