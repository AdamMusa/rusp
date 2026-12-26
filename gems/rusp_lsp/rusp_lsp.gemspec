# rusp_lsp: rusp lsp, the Rusp language server. A first-party development gem:
# an integration directory (integration.rusp) with this gemspec, versioned with
# rusp itself. `gem "rusp_lsp"` in the Gemfile's development group turns it on;
# it is never part of a release build. `gem build rusp_lsp.gemspec` packages it.
rusp_version = File.read(File.expand_path("../../lib/rusp.rb", __dir__))[/^\s*VERSION = "([^"]+)"/, 1]

Gem::Specification.new do |spec|
  spec.name = "rusp_lsp"
  spec.version = rusp_version
  spec.summary = "rusp lsp: the Rusp language server (diagnostics while typing, completion, definition, hover)"
  spec.description = "`rusp lsp` for editors: Rusp's own checks on every keystroke (views, partials, layouts, " \
                     "routes, columns, models, callbacks, locale keys), Spinel's whole-program analysis on save, " \
                     "completion, go to definition, hover with inferred types and document symbols, over LSP."
  spec.authors = ["Rusp"]
  spec.license = "MIT"
  spec.files = Dir["integration.rusp", "README.md", "*.rb", "lsp/*.rb"]
  spec.require_paths = ["."]
  spec.add_dependency "rusp", "= #{rusp_version}"
end
