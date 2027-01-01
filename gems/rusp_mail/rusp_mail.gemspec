# rusp_mail: the development mailbox for Rusp apps (mount Rusp::Mailbox => "/mail"), like letter_opener_web. One of Rusp's tools,
# a first-party gem: an integration directory (integration.rusp) with this gemspec,
# versioned with rusp itself. `rusp new` puts it in the Gemfile; the rusp gem carries
# a copy (gems/rusp_mail), so `rusp new` and the generators work before `bundle install`.
# script/release_gem.rb builds it into pkg/.
rusp_version = File.read(File.expand_path("../../lib/rusp.rb", __dir__))[/^\s*VERSION = "([^"]+)"/, 1]

Gem::Specification.new do |spec|
  spec.name = "rusp_mail"
  spec.version = rusp_version
  spec.summary = "the development mailbox for Rusp apps (mount Rusp::Mailbox => \"/mail\"), like letter_opener_web"
  spec.description = "Rusp's development mailbox: every mail the app sends in development, with its HTML, text, source and attachments, compiled into development builds when config/routes.rb mounts Rusp::Mailbox. Sending mail (Rusp::Mailer, ActionMailer::Base) is Rusp's core."
  spec.authors = ["Rusp"]
  spec.license = "MIT"
  spec.homepage = "https://github.com/AdamMusa/rusp"
  spec.files = Dir["integration.rusp", "README.md", "*.rb"]
  spec.require_paths = ["."]
  spec.add_dependency "rusp", "= #{rusp_version}"
end
