# frozen_string_literal: true

# The rusp gem: the rusp command (exe/rusp and the CLI's Ruby, cli/), the
# framework (lib/), the first-party gems every new app's Gemfile names
# (rusp_sqlite, rusp_linter, rusp_console, rusp_lsp, and the tools: rusp_auth,
# rusp_admin, rusp_dashboard, rusp_jobs, rusp_mail), the installer and its
# toolchain.json. What is compiled for a platform, or large, is a release
# asset downloaded the first time a command needs it, checked against the
# sha256 toolchain.json carries: Spinel with Fluxpinel, SQLite (for an app
# on SQLite); rusp_pg and rusp_mysql are their own gems, installed when an
# app's database needs them (docs/tooling.md).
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
    The gem holds the rusp command and the framework, in Ruby; `rusp check
    --fix`, run once, downloads Spinel, SQLite and the language server into
    ~/.cache/rusp, each verified against the sha256 the gem carries, and
    compiles what the development commands need. Needs a C compiler.
  DESC
  spec.post_install_message = "Next: rusp check --fix (installs the toolchain once), then rusp new myapp"
  spec.homepage = "https://github.com/AdamMusa/rusp"
  spec.required_ruby_version = ">= 3.1"
  spec.metadata = {
    "rubygems_mfa_required" => "true",
    "source_code_uri" => "https://github.com/AdamMusa/rusp",
    "changelog_uri" => "https://github.com/AdamMusa/rusp/blob/main/CHANGELOG.md",
    "bug_tracker_uri" => "https://github.com/AdamMusa/rusp/issues"
  }

  # Committed files only (git ls-files: nothing untracked or ignored).
  # Left out: the SQLite amalgamation (9 MB; `rusp check --fix` downloads
  # it prebuilt), the adapter gems (rusp_pg, rusp_mysql: their own gems,
  # which `rusp check --fix` installs in an app that needs one), cli/build.sh (a
  # clone's). test/gem_install_feature_test.rb fails above GEM_LIMIT.
  dirs = %w[lib/ cli/ installer/ gems/rusp_sqlite/ gems/rusp_linter/ gems/rusp_console/ gems/rusp_lsp/
            gems/rusp_auth/ gems/rusp_admin/ gems/rusp_dashboard/ gems/rusp_jobs/ gems/rusp_mail/]
  files = %w[exe/rusp vendor/sqlite/README.md vendor/sqlite/build.sh vendor/sqlite/stub.c SPINEL_VERSION CHANGELOG.md LICENSE README.md]
  listed = IO.popen(["git", "-C", __dir__, "ls-files", "-z"], &:read).to_s.split("\0")
  spec.files = listed.select do |f|
    (files.include?(f) || dirs.any? { |d| f.start_with?(d) }) && f != "cli/build.sh" && File.file?(File.join(__dir__, f))
  end
  spec.bindir = "exe"
  spec.executables = ["rusp"]
  spec.require_paths = ["installer"]
end
