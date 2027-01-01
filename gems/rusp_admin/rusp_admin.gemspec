# rusp_admin: the admin panel for Rusp apps (mount Rusp::Admin => "/admin"), like the Django admin. One of Rusp's tools,
# a first-party gem: an integration directory (integration.rusp) with this gemspec,
# versioned with rusp itself. `rusp new` puts it in the Gemfile; the rusp gem carries
# a copy (gems/rusp_admin), so `rusp new` and the generators work before `bundle install`.
# script/release_gem.rb builds it into pkg/.
rusp_version = File.read(File.expand_path("../../lib/rusp.rb", __dir__))[/^\s*VERSION = "([^"]+)"/, 1]

Gem::Specification.new do |spec|
  spec.name = "rusp_admin"
  spec.version = rusp_version
  spec.summary = "the admin panel for Rusp apps (mount Rusp::Admin => \"/admin\"), like the Django admin"
  spec.description = "Rusp's admin panel: resource tables with search, filters, scopes and bulk actions, forms, an audit log, the Groups page and its own login, compiled into the binary when config/routes.rb mounts Rusp::Admin."
  spec.authors = ["Rusp"]
  spec.license = "MIT"
  spec.homepage = "https://github.com/AdamMusa/rusp"
  spec.files = Dir["integration.rusp", "README.md", "*.rb"]
  spec.require_paths = ["."]
  spec.add_dependency "rusp", "= #{rusp_version}"
  spec.add_dependency "rusp_auth", "= #{rusp_version}" # the permissions the admin enforces (Rusp::Authorization)
end
