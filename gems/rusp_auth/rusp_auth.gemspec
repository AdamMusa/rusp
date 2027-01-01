# rusp_auth: authentication for Rusp apps: rusp generate authentication, two-factor sign-in, OAuth, permissions and groups. One of Rusp's tools,
# a first-party gem: an integration directory (integration.rusp) with this gemspec,
# versioned with rusp itself. `rusp new` puts it in the Gemfile; the rusp gem carries
# a copy (gems/rusp_auth), so `rusp new` and the generators work before `bundle install`.
# script/release_gem.rb builds it into pkg/.
rusp_version = File.read(File.expand_path("../../lib/rusp.rb", __dir__))[/^\s*VERSION = "([^"]+)"/, 1]

Gem::Specification.new do |spec|
  spec.name = "rusp_auth"
  spec.version = rusp_version
  spec.summary = "authentication for Rusp apps: rusp generate authentication, two-factor sign-in, OAuth, permissions and groups"
  spec.description = "Rusp's authentication gem: `rusp generate authentication` (users, sessions, sign up/in/out, password reset, email confirmation, TOTP two-factor sign-in, magic links, rate limits, written into the app as its own code), `rusp generate oauth`, Rusp::TOTP, Rusp::OAuth and Rusp::Authorization (permissions, groups, superusers)."
  spec.authors = ["Rusp"]
  spec.license = "MIT"
  spec.homepage = "https://github.com/AdamMusa/rusp"
  spec.files = Dir["integration.rusp", "README.md", "*.rb"]
  spec.require_paths = ["."]
  spec.add_dependency "rusp", "= #{rusp_version}"
end
