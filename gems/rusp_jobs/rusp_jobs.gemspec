# rusp_jobs: the job monitor for Rusp apps (mount Rusp::Jobs => "/jobs"), like Mission Control Jobs. One of Rusp's tools,
# a first-party gem: an integration directory (integration.rusp) with this gemspec,
# versioned with rusp itself. `rusp new` puts it in the Gemfile; the rusp gem carries
# a copy (gems/rusp_jobs), so `rusp new` and the generators work before `bundle install`.
# script/release_gem.rb builds it into pkg/.
rusp_version = File.read(File.expand_path("../../lib/rusp.rb", __dir__))[/^\s*VERSION = "([^"]+)"/, 1]

Gem::Specification.new do |spec|
  spec.name = "rusp_jobs"
  spec.version = rusp_version
  spec.summary = "the job monitor for Rusp apps (mount Rusp::Jobs => \"/jobs\"), like Mission Control Jobs"
  spec.description = "Rusp's job monitor: queues, running, scheduled, failed and finished jobs, with retry, discard and pause, live, compiled into the binary when config/routes.rb mounts Rusp::Jobs. The job API itself (Rusp::Job, ActiveJob::Base) is Rusp's core."
  spec.authors = ["Rusp"]
  spec.license = "MIT"
  spec.homepage = "https://github.com/AdamMusa/rusp"
  spec.files = Dir["integration.rusp", "README.md", "*.rb"]
  spec.require_paths = ["."]
  spec.add_dependency "rusp", "= #{rusp_version}"
end
