#!/usr/bin/env ruby
# frozen_string_literal: true

# Prepares a release of the rusp gem. It never publishes: it prints the
# commands to run by hand (they need the RubyGems account and its MFA device).
#
#   ruby script/release_gem.rb [VERSION] [--test]
#
# VERSION  sets Rusp::VERSION in lib/rusp.rb (the gemspec and cli/build.sh
#          read it there), dates the "## VERSION (unreleased)" heading of
#          CHANGELOG.md, and commits both locally. Without it, the current
#          version is built as it is.
# --test   then runs test/gem_install_feature_test.rb on the built gem
#          (installs it in a scratch GEM_HOME; needs Spinel).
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

# The gem is the launcher; what it installs is the release assets, which
# installer/toolchain.json (shipped in the gem) must describe for this version.
require "json"
tc = File.exist?("installer/toolchain.json") ? JSON.parse(File.read("installer/toolchain.json")) : {}
missing = []
missing << "it is for #{tc["version"].inspect}" unless tc["version"] == version
missing << "no framework asset" unless tc.dig("assets", "framework")
missing << "no prebuilt rusp command" if (tc.dig("assets", "cli") || {}).empty?
missing << "no Spinel asset" if (tc.dig("assets", "spinel") || {}).empty?
missing << "no prebuilt SQLite" if (tc.dig("assets", "sqlite") || {}).reject { |k, _| k == "key" }.empty?
unless missing.empty?
  abort "release_gem: installer/toolchain.json is not ready for #{version} (#{missing.join("; ")}).\n" \
        "Run `ruby script/release_toolchain.rb --spinel DIR` on each platform's machine, commit\n" \
        "installer/toolchain.json, and run this again."
end
plats = (tc.dig("assets", "cli") || {}).keys.sort
puts "toolchain  #{version}: framework, rusp command for #{plats.join(", ")}, Spinel #{tc["spinel"].to_s[0, 12]}"

Dir.mkdir("pkg") unless Dir.exist?("pkg")
gem = "pkg/rusp-#{version}.gem"
File.delete(gem) if File.exist?(gem)
run!("gem", "build", "rusp.gemspec", "--output", gem)
files = IO.popen(["tar", "-xOf", gem, "data.tar.gz"]) { |io| IO.popen(%w[tar -tzf -], in: io, &:read) }.lines.size
puts "built      #{gem} (#{files} files, #{(File.size(gem) / 1024.0 / 1024).round(1)} MB)"

if test
  run!("ruby", "test/gem_install_feature_test.rb", env: { "RUSP_GEM" => File.expand_path(gem) })
end

puts <<~TXT

  Nothing was published. To release #{version}, run these yourself (gem push asks
  for your RubyGems MFA code or security key):

    gh release upload v#{version} pkg/rusp-framework-#{version}.tar.gz pkg/rusp-cli-#{version}-*.tar.gz pkg/spinel-*.tar.gz pkg/sqlite-*.tar.gz --clobber
    gem push #{gem}
    git tag -a v#{version} -m "Rusp #{version}"
    git push origin master v#{version}
TXT
