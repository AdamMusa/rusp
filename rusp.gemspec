# frozen_string_literal: true

# The rusp gem: only the launcher. exe/rusp, installer/rusp_installer.rb
# and installer/toolchain.json (every release asset of this version with its
# URL, size and sha256); `rusp check --fix` downloads the framework, the
# rusp command and Spinel and checks each against it (docs/tooling.md).
#   gem build rusp.gemspec        (script/release_gem.rb does the release;
#                                  script/release_toolchain.rb the assets)

VERSION_LINE = /^\s*VERSION = "([^"]+)"/

Gem::Specification.new do |spec|
  spec.name = "rusp"
  spec.version = File.read(File.join(__dir__, "lib/rusp.rb"))[VERSION_LINE, 1]
  spec.authors = ["Rusp contributors"]
  spec.license = "MIT"
  spec.summary = "A Ruby full-stack web framework built on top of Spinel."
  spec.description = <<~DESC
    Rusp is a Ruby full-stack web framework built on top of Spinel. You write
    your application in the Ruby you already know, organized the way you
    already know, and Rusp turns it into a single native executable you can
    copy to any server. It includes routing, models and migrations on SQLite,
    PostgreSQL or MySQL, views and components, WebSocket channels with
    presence, background jobs, mail, authentication and an admin panel.
    The gem is the launcher: `rusp check --fix` installs the framework, the
    rusp command and Spinel for this version into ~/.cache/rusp, each verified
    against the sha256 the gem carries. Needs a C compiler.
  DESC
  spec.homepage = "https://github.com/AdamMusa/rusp"
  spec.required_ruby_version = ">= 3.1"
  spec.metadata = {
    "rubygems_mfa_required" => "true",
    "source_code_uri" => "https://github.com/AdamMusa/rusp",
    "changelog_uri" => "https://github.com/AdamMusa/rusp/blob/main/CHANGELOG.md",
    "bug_tracker_uri" => "https://github.com/AdamMusa/rusp/issues"
  }

  # Committed files only (git ls-files: nothing untracked or ignored): the
  # launcher, the installer and its toolchain.json, the license and README.
  # A few tens of kilobytes; test/gem_install_feature_test.rb fails above 100 KB.
  wanted = %w[exe/rusp installer/rusp_installer.rb installer/toolchain.json LICENSE README.md]
  listed = IO.popen(["git", "-C", __dir__, "ls-files", "-z"], &:read).to_s.split("\0")
  spec.files = listed.select { |f| wanted.include?(f) && File.file?(File.join(__dir__, f)) }
  spec.bindir = "exe"
  spec.executables = ["rusp"]
  spec.require_paths = ["installer"]
end
