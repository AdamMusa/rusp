# frozen_string_literal: true

# The rusp gem: the `rusp` command (exe/rusp, which compiles cli/rusp.rb
# with Spinel on first use) and everything it compiles apps from.
#   gem build rusp.gemspec        (script/release_gem.rb does the release)

VERSION_LINE = /^\s*VERSION = "([^"]+)"/

Gem::Specification.new do |spec|
  spec.name = "rusp"
  spec.version = File.read(File.join(__dir__, "lib/rusp.rb"))[VERSION_LINE, 1]
  spec.authors = ["Rusp contributors"]
  spec.license = "MIT"
  spec.summary = "A full-stack Ruby web framework that Spinel compiles to one native executable (pre-release)."
  spec.description = <<~DESC
    Rusp is a full-stack Ruby web framework (routing, models and migrations,
    controllers, views, background jobs, mail, WebSocket channels) built on
    Spinel, the ahead-of-time Ruby compiler: an application and the framework
    become a single native executable. This is a pre-release; APIs may change
    between versions. The rusp command needs Spinel and a C compiler; it
    compiles itself with Spinel the first time it runs (rusp doctor checks the
    toolchain and prints the install steps).
  DESC
  spec.homepage = "https://github.com/AdamMusa/rusp"
  spec.required_ruby_version = ">= 3.1"
  spec.metadata = {
    "rubygems_mfa_required" => "true",
    "source_code_uri" => "https://github.com/AdamMusa/rusp",
    "changelog_uri" => "https://github.com/AdamMusa/rusp/blob/master/CHANGELOG.md",
    "bug_tracker_uri" => "https://github.com/AdamMusa/rusp/issues"
  }

  # Committed files only (git ls-files: nothing untracked or ignored), and of
  # those only what `rusp new`, `rusp build` and `rusp server` read: the
  # framework, the CLI and its templates, the vendored SQLite, the pinned
  # Spinel revision. Tests, examples, benchmarks and docs stay in the
  # repository.
  dirs = %w[exe/ cli/ lib/ vendor/sqlite/]
  top = %w[SPINEL_VERSION LICENSE README.md CHANGELOG.md rusp.gemspec]
  listed = IO.popen(["git", "-C", __dir__, "ls-files", "-z"], &:read).to_s.split("\0")
  spec.files = listed.select do |f|
    (top.include?(f) || dirs.any? { |d| f.start_with?(d) }) && File.file?(File.join(__dir__, f))
  end
  spec.bindir = "exe"
  spec.executables = ["rusp"]
  spec.require_paths = ["lib"]
end
