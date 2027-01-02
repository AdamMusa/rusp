# rusp_dashboard: the live dashboard for Rusp apps (mount Rusp::Dashboard => "/dashboard"), like Phoenix LiveDashboard. One of Rusp's tools,
# a first-party gem: an integration directory (integration.rusp) with this gemspec,
# versioned with rusp itself. `rusp new` puts it in the Gemfile; the rusp gem carries
# a copy (gems/rusp_dashboard), so `rusp new` and the generators work before `bundle install`.
# script/release_gem.rb builds it into pkg/.
rusp_version = File.read(File.expand_path("../../lib/rusp.rb", __dir__))[/^\s*VERSION = "([^"]+)"/, 1]

Gem::Specification.new do |spec|
  spec.name = "rusp_dashboard"
  spec.version = rusp_version
  spec.summary = "the live dashboard for Rusp apps (mount Rusp::Dashboard => \"/dashboard\"), like Phoenix LiveDashboard"
  spec.description = "Rusp's dashboard: requests, processes, memory, the database, jobs and the app's own metrics, live, compiled into the binary when config/routes.rb mounts Rusp::Dashboard."
  spec.authors = ["Rusp"]
  spec.license = "MIT"
  spec.homepage = "https://github.com/AdamMusa/rusp"
  spec.files = Dir["integration.rusp", "README.md", "*.rb"]
  spec.require_paths = ["."]
  spec.add_dependency "rusp", "= #{rusp_version}"
end
