#!/usr/bin/env ruby
# frozen_string_literal: true

# Prepares a release of the rusp gem, the database adapter gems
# (gems/rusp_sqlite, rusp_pg, rusp_mysql) and the development gems
# (gems/rusp_linter, rusp_hot_reload, rusp_console) into pkg/. It never publishes: it prints the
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

pinned = File.read("SPINEL_VERSION").strip[0, 12]
unless File.read("README.md").include?("git checkout #{pinned}")
  abort "release_gem: README.md's Spinel install steps do not check out #{pinned} (SPINEL_VERSION); update them first"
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

Dir.mkdir("pkg") unless Dir.exist?("pkg")
gem = "pkg/rusp-#{version}.gem"
File.delete(gem) if File.exist?(gem)
run!("gem", "build", "rusp.gemspec", "--output", gem)
files = IO.popen(["tar", "-xOf", gem, "data.tar.gz"]) { |io| IO.popen(%w[tar -tzf -], in: io, &:read) }.lines.size
puts "built      #{gem} (#{files} files, #{(File.size(gem) / 1024.0 / 1024).round(1)} MB)"

# The database adapter gems and the development gems (gems/rusp_*),
# versioned with rusp itself.
FIRST_PARTY_GEMS = %w[rusp_sqlite rusp_pg rusp_mysql rusp_linter rusp_hot_reload rusp_console]
adapter_pkgs = FIRST_PARTY_GEMS.map do |g|
  out = File.expand_path("pkg/#{g}-#{version}.gem")
  File.delete(out) if File.exist?(out)
  Dir.chdir(File.join(ROOT, "gems", g)) { run!("gem", "build", "#{g}.gemspec", "--output", out) }
  puts "built      pkg/#{g}-#{version}.gem"
  "pkg/#{g}-#{version}.gem"
end

if test
  run!("ruby", "test/gem_install_feature_test.rb", env: { "RUSP_GEM" => File.expand_path(gem) })
end

puts <<~TXT

  Nothing was published. To release #{version}, run these yourself (gem push asks
  for your RubyGems MFA code or security key):

    gem push #{gem}
#{adapter_pkgs.map { |p| "    gem push #{p}\n" }.join}    git tag -a v#{version} -m "Rusp #{version}"
    git push origin master v#{version}
TXT
