#!/usr/bin/env ruby
# frozen_string_literal: true

# Builds the release assets `rusp check --fix` installs, for this machine's
# platform, and records them in toolchain.json. Publishes nothing: it
# prints the `gh release` commands for you to run.
#
#   ruby script/release_toolchain.rb --spinel DIR [--out pkg] [--base-url URL] [--no-spinel] [--no-cli]
#
#   --spinel DIR    a Spinel checkout of SPINEL_VERSION's repository, built at its
#                   revision, with Fluxpinel (make deps && make && make fluxpinel)
#   --out DIR       where the assets and toolchain.json go (default pkg/)
#   --base-url URL  where they will be downloaded from (default: this
#                   version's GitHub release)
#   --toolchain F   the toolchain.json to merge into and rewrite (default
#                   installer/toolchain.json, the one the gem ships)
#   --no-spinel, --no-cli, --no-sqlite, --no-framework
#                   leave that asset out (another machine builds it)
#   --sign KEY      an Ed25519 private key (PEM; keep it out of the repository):
#                   its public key joins toolchain.json's "signing_keys", and
#                   toolchain-<version>.json with its .sig are written for
#                   `rusp upgrade` from older versions (installer/rusp_installer.rb)
#
# Assets (each a .tar.gz, its sha256 and size in toolchain.json):
#   rusp-framework-<version>.tar.gz         lib/, cli/, vendor/sqlite/, gems/, SPINEL_VERSION, LICENSE
#   rusp-cli-<version>-<platform>.tar.gz    the rusp command, relocatable (-D RUSP_PORTABLE=true)
#   sqlite-<key>-<platform>.tar.gz          the vendored SQLite as vendor/sqlite/build.sh compiles it:
#                                           librusp_sqlite3.a (FTS5), nofts/librusp_sqlite3.a, the shared
#                                           library for rusp server, with build.sh's stamps; key: a hash of
#                                           vendor/sqlite (source and flags), RuspInstaller.sqlite_key
#   spinel-<rev>-<platform>.tar.gz          spinel, Fluxpinel and the runtime they use (lib/, include/,
#                                           builtins/, packages/, Fluxpinel's lib/ and its build kit,
#                                           which it finds beside itself), Spinel's LICENSE; no tools, tests,
#                                           emscripten, threaded or C-extension runtimes, pch. Built by
#                                           script/release_build.sh: Fluxpinel links libffi, OpenSSL and
#                                           libcrypt statically, and nothing needs more than glibc 2.28
#                                           or macOS 12 (script/release_audit.rb)
# toolchain.json keeps the other platforms' entries, so each platform's
# machine adds its own; commit it before `gem build`, which ships it.
require "digest"
require "fileutils"
require "json"
require "open3"
require "rubygems/package"
require "tmpdir"
require "zlib"
require_relative "../installer/rusp_installer"
require_relative "release_checks"

ROOT = File.expand_path("..", __dir__)
VERSION = File.read(File.join(ROOT, "lib/rusp.rb"))[/^\s*VERSION = "([^"]+)"/, 1]
PIN = File.read(File.join(ROOT, "SPINEL_VERSION")).lines.map(&:strip)
REV = PIN[0].to_s
REPO = PIN[1].to_s.empty? ? "https://github.com/AdamMusa/spinel" : PIN[1].to_s

opts = { "out" => File.join(ROOT, "pkg"), "toolchain" => File.join(ROOT, "installer/toolchain.json"),
         "base-url" => "https://github.com/AdamMusa/rusp/releases/download/v#{VERSION}" }
args = ARGV.dup
until args.empty?
  a = args.shift
  case a
  when "--no-spinel", "--no-cli", "--no-sqlite", "--no-framework" then opts[a.delete_prefix("--")] = true
  when "--spinel", "--out", "--base-url", "--toolchain", "--sign" then opts[a.delete_prefix("--")] = args.shift.to_s
  else abort "usage: ruby script/release_toolchain.rb --spinel DIR [--out DIR] [--base-url URL] [--toolchain FILE] [--no-spinel] [--no-cli]"
  end
end
ReleaseChecks.spinel_pin!(ROOT, VERSION, "release_toolchain")
PLATFORM = RuspInstaller.platform
abort "release_toolchain: no assets for this platform (#{RUBY_PLATFORM})" if PLATFORM.empty?
# Windows: programs are .exe, and the archive holds no links (making one
# there needs a privilege a user may not have): each is the file it names.
WINDOWS = PLATFORM.start_with?("windows")
def exe(name) = WINDOWS ? "#{name}.exe" : name
OUT = File.expand_path(opts["out"])
FileUtils.mkdir_p(OUT)
spinel_dir = opts["spinel"].to_s.empty? ? "" : File.expand_path(opts["spinel"])
need_spinel = !opts["no-spinel"] || !opts["no-cli"]
if need_spinel
  # (Windows: spinel.exe, or the copy MSYS2's `ln -s` makes, spinel)
  spinel_bin = [exe("spinel"), "spinel"].map { |n| File.join(spinel_dir, n) }.find { |f| File.file?(f) }
  abort "release_toolchain: --spinel DIR (a built Spinel checkout) is needed" unless spinel_bin && (WINDOWS || File.executable?(spinel_bin))
  have = IO.popen([spinel_bin, "-v"], &:read).to_s[/\(([0-9a-f]+)\)/, 1].to_s
  abort "release_toolchain: #{spinel_dir} is Spinel #{have}, not #{REV[0, 12]} (SPINEL_VERSION)" unless REV.start_with?(have) && !have.empty?
  origin = IO.popen(["git", "-C", spinel_dir, "remote", "get-url", "origin"], err: File::NULL, &:read).to_s.strip
  key = ->(u) { u.sub(%r{/+\z}, "").sub(/\.git\z/, "").downcase }
  unless origin.empty? || key.call(origin) == key.call(REPO)
    warn "release_toolchain: warning: #{spinel_dir} is a clone of #{origin}, but SPINEL_VERSION pins #{REPO}; " \
         "its revision #{REV[0, 12]} is the same commit, and the asset records #{REPO}"
  end
end

# A reproducible .tar.gz of [path in the archive, file on disk] pairs
# (directories implied, links kept as links, fixed times and owners).
def tarball(out, entries)
  File.open(out, "wb") do |f|
    gz = Zlib::GzipWriter.new(f, Zlib::BEST_COMPRESSION)
    gz.mtime = Time.at(0)
    Gem::Package::TarWriter.new(gz) do |tar|
      entries.sort_by(&:first).each do |name, path|
        if path.is_a?(Array) # [:link, target]: a link of the archive's own
          tar.add_symlink(name, path[1], 0o777)
          next
        end
        st = WINDOWS ? File.stat(path) : File.lstat(path)
        if st.symlink?
          tar.add_symlink(name, File.readlink(path), 0o777)
        elsif st.directory?
          tar.mkdir(name, 0o755)
        else
          mode = (st.mode & 0o111).zero? && !name.end_with?(".exe") ? 0o644 : 0o755
          tar.add_file_simple(name, mode, st.size) { |io| File.open(path, "rb") { |src| IO.copy_stream(src, io) } }
        end
      end
    end
    gz.close
  end
  out
end

def record(out)
  { "name" => File.basename(out), "size" => File.size(out), "sha256" => Digest::SHA256.file(out).hexdigest }
end

built = []

# the framework (platform-independent): committed files only
files = IO.popen(["git", "-C", ROOT, "ls-files", "-z", "--", "lib", "cli", "vendor/sqlite", "gems", "SPINEL_VERSION", "LICENSE", "CHANGELOG.md"], &:read).split("\0")
files = files.select { |f| File.file?(File.join(ROOT, f)) || File.symlink?(File.join(ROOT, f)) }
unless opts["no-framework"]
  fw = tarball(File.join(OUT, "rusp-framework-#{VERSION}.tar.gz"), files.map { |f| [f, File.join(ROOT, f)] })
  built << ["framework", nil, record(fw)]
  puts "built      #{fw} (#{files.size} files)"
end

# the rusp command, relocatable
unless opts["no-cli"]
  Dir.mktmpdir("rusp-cli") do |dir|
    bin = File.join(dir, "rusp")
    out, st = Open3.capture2e(File.join(spinel_dir, "spinel"), File.join(ROOT, "cli/rusp.rb"), "-o", bin, "-D", "RUSP_PORTABLE=true")
    abort "release_toolchain: compiling the rusp command failed:\n#{out.lines.last(20).join}" unless st.success? && File.executable?(bin)
    cli = tarball(File.join(OUT, "rusp-cli-#{VERSION}-#{PLATFORM}.tar.gz"), [["rusp", bin]])
    built << ["cli", PLATFORM, record(cli)]
    puts "built      #{cli}"
  end
end

# SQLite, compiled as `rusp build` and `rusp server` compile it (CC unset:
# build.sh's stamps then match a user's default compiler, so it is reused)
unless opts["no-sqlite"]
  key = RuspInstaller.sqlite_key(ROOT)
  Dir.mktmpdir("rusp-sqlite") do |dir|
    env = { "RUSP_SQLITE_DIR" => dir, "CC" => nil }
    [[], ["nofts"], ["shared"]].each do |arg|
      out, st = Open3.capture2e(env, "sh", File.join(ROOT, "vendor/sqlite/build.sh"), *arg)
      abort "release_toolchain: compiling SQLite #{arg.join} failed:\n#{out}" unless st.success?
    end
    entries = Dir.glob("**/*", base: dir).select { |f| File.file?(File.join(dir, f)) }.map { |f| [f, File.join(dir, f)] }
    sq = tarball(File.join(OUT, "sqlite-#{key}-#{PLATFORM}.tar.gz"), entries)
    built << ["sqlite", PLATFORM, record(sq), key]
    puts "built      #{sq} (#{entries.map(&:first).sort.join(", ")})"
  end
end

# Spinel: what compiling an app and running Fluxpinel read
unless opts["no-spinel"]
  keep = []
  add = lambda do |rel|
    path = File.join(spinel_dir, rel)
    next unless File.exist?(path) || File.symlink?(path)
    if File.directory?(path) && !File.symlink?(path)
      Dir.glob("**/*", File::FNM_DOTMATCH, base: path).each do |sub|
        next if sub.end_with?("/.") || sub == "." || sub.split("/").include?(".git")
        full = File.join(path, sub)
        keep << ["#{rel}/#{sub}", full] if File.file?(full) || File.symlink?(full)
      end
    else
      keep << [rel, path]
    end
  end
  [exe("spinel"), WINDOWS ? "spinel" : nil, WINDOWS ? "bin/libfluxpinel.a" : nil, "LICENSE", "AUTHORS", exe("bin/spinel"), exe("bin/fluxpinel"), "include", "builtins", "packages",
   "fluxpinel/build", "fluxpinel/lib", "fluxpinel/deps/libs"].compact.uniq.each { |r| add.call(r) }
  Dir.children(File.join(spinel_dir, "lib")).each do |c|
    next if c == "emscripten" || c == "pch" || c.include?("_mt") || c.include?("cext")
    add.call("lib/#{c}")
  end
  # (build-time leftovers: objects, and the probe and generator programs, which nothing runs later)
  keep.reject! { |name, _| name.match?(%r{\Afluxpinel/build/(.*\.(o|d)|link_test|bop_gen)(\.exe)?\z}) }
  repo_dir = Dir.mktmpdir("rusp-repo")
  repo_file = File.join(repo_dir, ".rusp-repository")
  File.write(repo_file, "#{REPO}\n")
  keep << [".rusp-repository", repo_file] # where this Spinel is from (rusp check compares it with the pin)
  flux = File.join(spinel_dir, exe("fluxpinel/build/fluxpinel"))
  if keep.none? { |n, _| n == exe("bin/fluxpinel") } && File.executable?(flux)
    # where Rusp and the installer look for it
    keep << [exe("bin/fluxpinel"), WINDOWS ? flux : [:link, "../fluxpinel/build/fluxpinel"]]
  end
  if keep.none? { |n, _| n == exe("bin/fluxpinel") }
    # (Windows: Fluxpinel is not ported yet; the development commands run a compiled build there)
    abort "release_toolchain: #{spinel_dir} has no Fluxpinel (make fluxpinel)" unless WINDOWS
    warn "release_toolchain: no Fluxpinel in #{spinel_dir}: the Windows Spinel goes without it"
  end
  sp = tarball(File.join(OUT, "spinel-#{REV}-#{PLATFORM}.tar.gz"), keep)
  FileUtils.rm_rf(repo_dir)
  built << ["spinel", PLATFORM, record(sp)]
  puts "built      #{sp} (#{keep.size} files)"
end

# toolchain.json: this platform's entries replaced, the others kept
path = File.expand_path(opts["toolchain"])
tc = File.exist?(path) ? JSON.parse(File.read(path)) : {}
tc = {} unless tc["version"] == VERSION
tc["version"] = VERSION
tc["spinel"] = REV
tc["spinel_repo"] = REPO
# this version's CHANGELOG entry, for `rusp upgrade --dry-run` before anything is downloaded
log = File.exist?(File.join(ROOT, "CHANGELOG.md")) ? File.read(File.join(ROOT, "CHANGELOG.md")) : ""
tc["changelog"] = log.split(/^(?=## )/).find { |sec| sec.start_with?("## #{VERSION}") || sec.start_with?("## v#{VERSION}") }.to_s.strip
tc["assets"] ||= {}
built.each do |kind, plat, rec, key|
  rec["url"] = "#{opts["base-url"].chomp("/")}/#{rec["name"]}"
  case kind
  when "framework" then tc["assets"]["framework"] = rec
  when "cli" then (tc["assets"]["cli"] ||= {})[plat] = rec
  when "spinel" then ((tc["assets"]["spinel"] ||= {})[REV] ||= {})[plat] = rec
  when "sqlite"
    s = tc["assets"]["sqlite"] ||= {}
    s.clear unless s["key"] == key # another vendor/sqlite: the other platforms' builds no longer match
    s["key"] = key
    s[plat] = rec
  end
end
signed = []
unless opts["sign"].to_s.empty?
  require "openssl"
  key = OpenSSL::PKey.read(File.read(File.expand_path(opts["sign"])))
  tc["signing_keys"] = ((tc["signing_keys"] || []) + [key.public_to_pem]).uniq
end
json = JSON.pretty_generate(tc) + "\n"
File.write(path, json)
File.write(File.join(OUT, "toolchain.json"), json)
File.write(File.join(OUT, "latest.json"), JSON.generate({ "version" => VERSION }) + "\n")
puts "wrote      #{path}"
unless opts["sign"].to_s.empty?
  # what an older rusp fetches for `rusp upgrade #{VERSION}`: the same bytes, signed
  named = File.join(OUT, "toolchain-#{VERSION}.json")
  File.write(named, json)
  File.write("#{named}.sig", [key.sign(nil, json)].pack("m0") + "\n")
  signed = [named, "#{named}.sig"]
  puts "signed     #{named}"
end
puts <<~TXT

  Nothing was published. To publish these assets (the gem's toolchain.json
  must match them: commit it, then build the gem with script/release_gem.rb):

    gh release create v#{VERSION} --draft --title "Rusp #{VERSION}" --notes-file CHANGELOG.md
    gh release upload v#{VERSION} #{(built.map { |b| File.join(OUT, b[2]["name"]) } + signed + [File.join(OUT, "latest.json")]).join(" ")} --clobber
TXT
