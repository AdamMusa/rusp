#!/usr/bin/env ruby
# frozen_string_literal: true

# Prepares a release of the rusp gem, the database adapter gems
# (gems/rusp_sqlite, rusp_pg, rusp_mysql), the development gems
# (gems/rusp_lsp, rusp_linter, rusp_console) and the tools' gems (gems/rusp_auth,
# rusp_admin, rusp_dashboard, rusp_jobs, rusp_mail) into pkg/. It never publishes: it prints the
# commands to run by hand (they need the RubyGems account and its MFA device).
#
#   ruby script/release_gem.rb [VERSION] [--toolchain FILE] [--test]
#
# VERSION  sets Rusp::VERSION in lib/rusp.rb (the gemspec and cli/build.sh
#          read it there), dates the "## VERSION (unreleased)" heading of
#          CHANGELOG.md, and commits both locally. Without it, the current
#          version is built as it is.
# --toolchain FILE
#          the toolchain.json the gem ships (release CI merges the four
#          platforms' into one); without it, the committed installer/toolchain.json
# --test   then runs test/gem_install_feature_test.rb on the built gem
#          (installs it in a scratch GEM_HOME; needs Spinel).
#
# Also builds the first-party gems (gems/rusp_sqlite, rusp_pg, rusp_mysql,
# rusp_lsp, rusp_linter, rusp_console, rusp_auth, rusp_admin, rusp_dashboard,
# rusp_jobs, rusp_mail), versioned with rusp, into pkg/.
#
# The gem is built from committed files only (rusp.gemspec lists them with
# git ls-files), so the working tree must have no changes to tracked files.

ROOT = File.expand_path("..", __dir__)
VERSION_LINE = /^(\s*VERSION = ")([^"]+)(")/
Dir.chdir(ROOT)

def run!(*cmd, env: {})
  system(env, *cmd) || abort("release_gem: failed: #{cmd.join(" ")}")
end

args = ARGV.dup
test = !args.delete("--test").nil?
toolchain = ""
if (i = args.index("--toolchain"))
  toolchain = File.expand_path(args[i + 1].to_s)
  args.slice!(i, 2)
  abort "release_gem: #{toolchain}: no such file" unless File.file?(toolchain)
end
wanted = args.shift
if !args.empty? || (wanted && !wanted.match?(/\A\d+\.\d+\.\d+(\.[0-9A-Za-z]+)*\z/))
  abort "usage: ruby script/release_gem.rb [VERSION] [--test]   (VERSION like 0.1.1 or 0.2.0.rc1)"
end

dirty = IO.popen(%w[git status --porcelain --untracked-files=no], &:read)
abort "release_gem: commit or set aside these changes first (the gem packages the working tree):\n#{dirty}" unless dirty.empty?

lib = File.read("lib/rusp.rb")
current = lib[VERSION_LINE, 2] or abort("release_gem: no VERSION line in lib/rusp.rb")
version = wanted || current
changelog = File.exist?("CHANGELOG.md") ? File.read("CHANGELOG.md") : ""
unless changelog.match?(/^## #{Regexp.escape(version)}\b/)
  abort "release_gem: CHANGELOG.md has no \"## #{version}\" section; add one (\"## #{version} (unreleased)\"), commit it, and run this again"
end

require_relative "release_checks"
ReleaseChecks.spinel_pin!(ROOT, version, "release_gem")
pinned = File.read("SPINEL_VERSION").lines.first.to_s.strip[0, 12]
unless File.read("docs/tooling.md").include?("git checkout #{pinned}")
  abort "release_gem: docs/tooling.md's manual Spinel install steps do not check out #{pinned} (SPINEL_VERSION); update them first"
end

if wanted
  changed = []
  if current != version
    File.write("lib/rusp.rb", lib.sub(VERSION_LINE) { "#{$1}#{version}#{$3}" })
    changed << "lib/rusp.rb"
  end
  dated = changelog.sub(/^## #{Regexp.escape(version)} \(unreleased\)$/) { "## #{version} (#{Time.now.strftime("%Y-%m-%d")})" }
  if dated != changelog
    File.write("CHANGELOG.md", dated)
    changed << "CHANGELOG.md"
  end
  unless changed.empty?
    run!("git", "commit", "-q", "-m", "Rusp #{version}", *changed)
    puts "committed  Rusp #{version} (#{changed.join(", ")})"
  end
end

# The gem is the rusp command and the framework, in Ruby; what it downloads
# is the release assets, which installer/toolchain.json (shipped in the gem)
# must describe for this version.
require "json"
tc_file = toolchain.empty? ? "installer/toolchain.json" : toolchain
tc = File.exist?(tc_file) ? JSON.parse(File.read(tc_file)) : {}
missing = []
missing << "it is for #{tc["version"].inspect}" unless tc["version"] == version
missing << "a framework or rusp command asset (the gem carries both)" if tc.dig("assets", "framework") || tc.dig("assets", "cli")
missing << "no Spinel asset" if (tc.dig("assets", "spinel") || {}).empty?
missing << "no prebuilt SQLite" if (tc.dig("assets", "sqlite") || {}).reject { |k, _| k == "key" || k == "source" }.empty?
missing << "no SQLite source" unless tc.dig("assets", "sqlite", "source")
unless missing.empty?
  abort "release_gem: installer/toolchain.json is not ready for #{version} (#{missing.join("; ")}).\n" \
        "Run `ruby script/release_toolchain.rb --spinel DIR` on each platform's machine, commit\n" \
        "installer/toolchain.json, and run this again."
end
plats = (tc.dig("assets", "spinel", tc["spinel"].to_s) || {}).keys.sort
puts "toolchain  #{version}: Spinel #{tc["spinel"].to_s[0, 12]} and SQLite for #{plats.join(", ")}, the SQLite source"

Dir.mkdir("pkg") unless Dir.exist?("pkg")
gem = "pkg/rusp-#{version}.gem"
File.delete(gem) if File.exist?(gem)
committed = File.read("installer/toolchain.json")
begin
  File.write("installer/toolchain.json", File.read(tc_file)) unless toolchain.empty? # the gem ships it
  run!("gem", "build", "rusp.gemspec", "--output", gem)
ensure
  File.write("installer/toolchain.json", committed)
end
files = IO.popen(["tar", "-xOf", gem, "data.tar.gz"]) { |io| IO.popen(%w[tar -tzf -], in: io, &:read) }.lines.size
puts "built      #{gem} (#{files} files, #{(File.size(gem) / 1024.0 / 1024).round(1)} MB)"

# The first-party gems (gems/rusp_*: the database adapters, the language
# server, the development gems and the tools every new app's Gemfile names),
# versioned with rusp itself, in the order they are pushed (rusp_admin
# requires rusp_auth); rusp_hello is the example, not released.
RELEASED_GEMS = %w[rusp_sqlite rusp_pg rusp_mysql rusp_lsp rusp_linter rusp_console rusp_auth rusp_admin rusp_dashboard rusp_jobs rusp_mail]
gems = [gem]
RELEASED_GEMS.each do |g|
  out = File.expand_path("pkg/#{g}-#{version}.gem")
  File.delete(out) if File.exist?(out)
  Dir.chdir(File.join(ROOT, "gems", g)) { run!("gem", "build", "#{g}.gemspec", "--output", out) }
  puts "built      pkg/#{g}-#{version}.gem"
  gems << "pkg/#{g}-#{version}.gem"
end

if test
  run!("ruby", "test/gem_install_feature_test.rb", env: { "RUSP_GEM" => File.expand_path(gem) })
end

puts <<~TXT

  Nothing was published. To release #{version}, run these yourself (gem push asks
  for your RubyGems MFA code or security key):

    gh release upload v#{version} pkg/spinel-*.tar.gz pkg/sqlite-*.tar.gz --clobber
#{gems.map { |g| "    gem push #{g}" }.join("\n")}
    git tag -a v#{version} -m "Rusp #{version}"
    git push origin master v#{version}
TXT
