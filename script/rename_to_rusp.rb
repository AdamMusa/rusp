#!/usr/bin/env ruby
# frozen_string_literal: true

# Renames the framework from Facet to Rusp (Ruby + Spinel), in place, in the
# git checkout this script lives in:
#
#   ruby script/rename_to_rusp.rb            # rename, then print a summary
#   ruby script/rename_to_rusp.rb --check    # change nothing; exit 1 if a rename is pending
#
# Run it on a clean tree (commit or set aside your work first). It is
# deterministic and idempotent: on any branch it applies the same rule to
# every tracked file, and a second run changes nothing.
#
# The rule (exactly this, nothing clever):
#   * text: in every tracked text file, "facet" -> "rusp", "Facet" -> "Rusp",
#     "FACET" -> "RUSP", wherever they occur, inside identifiers too
#     (Facet::, FacetMigration, facet_render_json, __facet_x, FACET_WORKERS,
#     crud-facet, libfacet_sqlite3.a, .facet, _facet_session, ...);
#   * paths: every tracked path containing facet/Facet/FACET is moved with
#     `git mv` to the same rule applied to the path (lib/facet/ -> lib/rusp/,
#     cli/facet.rb -> cli/rusp.rb, bench/crud-facet -> bench/crud-rusp, ...);
#   * kept verbatim (KEEP below): the English words facets/faceted/faceting
#     when they stand alone, the phrase "formerly Facet" (README's note on
#     the old name), the machine-wide benchmark lock /tmp/facet-bench.lock,
#     which every checkout on the machine must share whether or not it has
#     been renamed yet (bench/lock.sh, bench/bench_lock.rb), and two inputs
#     of fixed test vectors in test/unit/crypto_test.rb (the HMAC key
#     "facet-secret" and the OpenSSL-signed message "facet signature test");
#   * fixups (FIXUPS below): code that sliced a renamed literal by its length
#     (encrypted attributes' "rusp1:" prefix, live views' "rusp-value-"
#     attributes) is corrected after the rename;
#   * never touched (EXCLUDE below): competitor implementations under bench/
#     (and bench/campfire-ports), vendor/sqlite/sqlite3.[ch], build output,
#     dependency directories, *.sqlite3 files, and this script.
#
# No compatibility shims: there is no `Facet = Rusp` alias and no FACET_*
# fallback. FACET_* environment variables become RUSP_*, the _facet_* cookies
# become _rusp_*, `facet build` becomes `rusp build`.

require "fileutils"
require "open3"

ROOT = File.expand_path("..", __dir__)
SELF = "script/rename_to_rusp.rb"

# Paths (relative to ROOT) never read, rewritten or moved.
EXCLUDE = [
  [%r{\Ascript/rename_to_rusp\.rb\z}, "this script"],
  [%r{\Abench/campfire-ports(/|\z)}, "competitor: Campfire ports"],
  [%r{\Abench/[^/]*-c(/|\z)}, "competitor: C"],
  [%r{\Abench/c-[^/]*(/|\z)}, "competitor: C"],
  [%r{\Abench/[^/]*-rust[^/]*(/|\z)}, "competitor: Rust"],
  [%r{\Abench/rust-[^/]*(/|\z)}, "competitor: Rust"],
  [%r{\Abench/[^/]*-go[^/]*(/|\z)}, "competitor: Go"],
  [%r{\Abench/go-[^/]*(/|\z)}, "competitor: Go"],
  [%r{\Abench/[^/]*-bun(/|\z)}, "competitor: Bun"],
  [%r{\Abench/bun-[^/]*(/|\z)}, "competitor: Bun"],
  [%r{\Abench/[^/]*-node(/|\z)}, "competitor: Node"],
  [%r{\Abench/[^/]*-phoenix(/|\z)}, "competitor: Phoenix"],
  [%r{\Abench/phoenix-[^/]*(/|\z)}, "competitor: Phoenix"],
  [%r{\Abench/ws-[^/]*(/|\z)}, "competitor: WebSocket servers"],
  [%r{\Avendor/sqlite/sqlite3\.[ch]\z}, "vendored SQLite amalgamation"],
  [%r{(\A|/)(\.git|\.claude|node_modules|_build|target|deps|build)(/|\z)}, "build output or dependencies"],
  [%r{\.sqlite3(-[A-Za-z]+)?\z}, "SQLite database file"]
].freeze

# One pass over the text. A match of a KEEP alternative maps to itself; a
# bare facet/Facet/FACET maps through NAME. The alternatives are tried left to
# right at each position, so the kept forms win over the bare name.
KEEP = [
  "facet-bench\\.lock",                                  # machine-wide lock shared with un-renamed checkouts
  "\\bformerly (?:called |named |known as )?Facet\\b",   # README's note on the old name
  "\\b(?:[Ff]acet(?:s|ed|ing)|FACETS)\\b",               # English words, standing alone
  "\"facet-secret\"",                                    # HMAC key of a fixed test vector (test/unit/crypto_test.rb)
  "\"facet signature test\"",                            # message signed by OpenSSL in a fixed test vector (same file)
  "\"Facet RSA known-answer test\""                      # message of the RSA known-answer vectors (test/unit/rsa_test.rb)
].freeze
TOKEN = Regexp.new((KEEP + %w[facet Facet FACET]).join("|"))
NAME = { "facet" => "rusp", "Facet" => "Rusp", "FACET" => "RUSP" }.freeze
ANY = /facet/i

def rename(text)
  text.gsub(TOKEN) { |m| NAME.fetch(m, m) }
end

# Code that depends on the length of a renamed literal ("facet1:" is 7
# characters, "rusp1:" is 6). Applied after the rename, to the renamed path;
# each is an exact text replacement, done only where the old text is found,
# so a second run (or a run on an already renamed tree) changes nothing more.
FIXUPS = [
  ["lib/rusp/record/attributes.rb", # encrypted attributes: "rusp1:" + iv + "." + sealed
   'parts = v[7..].to_s.split(".")', 'parts = v[6..].to_s.split(".")'],
  ["lib/rusp/assets/rusp.js", # live views: rusp-value-* attributes
   'at.name.startsWith("rusp-value-")) v[at.name.slice(12)]', 'at.name.startsWith("rusp-value-")) v[at.name.slice(11)]']
].freeze
$fixed = []

def fixup(path, text)
  FIXUPS.each do |file, from, to|
    next unless file == path && text.include?(from)
    text = text.gsub(from, to)
    $fixed << path
  end
  text
end

def excluded(path)
  EXCLUDE.each { |re, why| return why if re.match?(path) }
  nil
end

def git(*args)
  out, err, st = Open3.capture3("git", *args, chdir: ROOT)
  abort "rename_to_rusp: git #{args.join(" ")} failed: #{err}" unless st.success?
  out
end

check = ARGV.include?("--check")
abort "usage: ruby #{SELF} [--check]" unless (ARGV - ["--check"]).empty?

# Tracked files, sorted, with their modes (symlinks and submodules are only moved).
entries = git("ls-files", "-s", "-z").split("\0").map do |line|
  meta, path = line.split("\t", 2)
  [path, meta.split(" ").first]
end.uniq { |path, _| path }.sort_by(&:first)

changed = []
moves = []
entries.each do |path, mode|
  next if excluded(path)
  full = File.join(ROOT, path)
  if mode == "100644" || mode == "100755"
    next unless File.file?(full) && !File.symlink?(full)
    data = File.binread(full)
    next if data.include?("\0") # binary
    renamed = fixup(rename(path), rename(data))
    if renamed != data
      changed << path
      File.binwrite(full, renamed) unless check
    end
  end
  target = rename(path)
  moves << [path, target] if target != path
end

unless check
  moves.each do |from, to|
    abort "rename_to_rusp: #{to} already exists; not moving #{from} onto it" if File.exist?(File.join(ROOT, to)) || File.symlink?(File.join(ROOT, to))
    FileUtils.mkdir_p(File.dirname(File.join(ROOT, to)))
    git("mv", "--", from, to)
  end
  # Directories emptied by the moves (git does not track directories).
  moves.map { |from, _| File.dirname(from) }.uniq.sort_by { |d| -d.length }.each do |dir|
    while dir != "." && Dir.exist?(File.join(ROOT, dir)) && Dir.empty?(File.join(ROOT, dir))
      Dir.rmdir(File.join(ROOT, dir))
      dir = File.dirname(dir)
    end
  end
end

# What is left, and why. (After --check, this is what a rename would leave
# plus what it would change.)
left = Hash.new { |h, k| h[k] = [] }
git("ls-files", "-z").split("\0").sort.each do |path|
  full = File.join(ROOT, path)
  why = excluded(path)
  next unless File.file?(full) && !File.symlink?(full)
  data = File.binread(full)
  next if data.include?("\0") || !ANY.match?(data)
  if why
    left[why] << [path, data.scan(ANY).size]
  else
    data.each_line.with_index(1) do |line, n|
      line.scan(TOKEN) { left["kept"] << ["#{path}:#{n}", line.strip[0, 140]] unless NAME.key?(Regexp.last_match(0)) }
    end
  end
end

puts(check ? "rename_to_rusp --check (nothing written)" : "rename_to_rusp: done")
puts "  files with text changes: #{changed.size}"
puts "  paths moved:             #{moves.size}"
puts "  length fixups applied:   #{$fixed.size}#{$fixed.empty? ? "" : " (#{$fixed.join(", ")})"}"
unless check
  moves.group_by { |f, _| f.split("/").first(2).join("/") }.each do |dir, ms|
    puts "    #{dir}: #{ms.size} (#{ms.first[0]} -> #{ms.first[1]}#{ms.size > 1 ? ", ..." : ""})"
  end
end
puts "  left as they are (facet/Facet/FACET still present):"
left.keys.sort.each do |why|
  if why == "kept"
    puts "    kept on purpose (KEEP):"
    left[why].each { |where, text| puts "      #{where}: #{text}" }
  else
    files = left[why].reject { |_, n| n.is_a?(String) }
    puts "    #{why}: #{files.size} file(s), #{files.sum { |_, n| n }} occurrence(s)"
    files.each { |f, n| puts "      #{f} (#{n})" }
  end
end
puts "  note: no compatibility shims. FACET_* environment variables are now RUSP_*" \
     " (FACET_* is no longer read), the _facet_* cookies are now _rusp_*, the CLI is" \
     " `rusp` (bin/rusp) and the module is Rusp."
exit(check && (changed.any? || moves.any?) ? 1 : 0)
