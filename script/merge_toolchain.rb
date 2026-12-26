#!/usr/bin/env ruby
# frozen_string_literal: true

# Merges the toolchain.json files that script/release_toolchain.rb wrote on
# each platform's machine (release CI: one per runner) into the one the gem
# ships, checking they describe the same release.
#
#   ruby script/merge_toolchain.rb [--sign KEY.pem] OUT.json IN.json...
#
# --sign: the Ed25519 key's public half joins "signing_keys", and
# toolchain-<version>.json with its .sig (what `rusp upgrade` from an older
# version fetches) are written beside OUT.
#
# They must agree on the version, the Spinel revision and repository, and
# the SQLite key; each platform's command, Spinel and SQLite entries are
# taken from the file that has them, the framework from any (it is the same
# tarball everywhere).
require "json"

args = ARGV.dup
key = nil
if (i = args.index("--sign"))
  require "openssl"
  key = OpenSSL::PKey.read(File.read(args[i + 1].to_s))
  args.slice!(i, 2)
end
out, *inputs = args
abort "usage: ruby script/merge_toolchain.rb OUT.json IN.json..." if out.nil? || inputs.empty?

merged = { "assets" => {} }
inputs.each do |path|
  tc = JSON.parse(File.read(path))
  %w[version spinel spinel_repo].each do |k|
    next if tc[k].to_s.empty?
    if merged[k] && merged[k] != tc[k]
      abort "merge_toolchain: #{path}: #{k} #{tc[k].inspect}, but another file says #{merged[k].inspect}"
    end
    merged[k] = tc[k]
  end
  merged["changelog"] ||= tc["changelog"] unless tc["changelog"].to_s.empty?
  merged["signing_keys"] = ((merged["signing_keys"] || []) + (tc["signing_keys"] || [])).uniq if tc["signing_keys"]
  a = tc["assets"] || {}
  if a["framework"]
    if merged["assets"]["framework"] && merged["assets"]["framework"]["sha256"] != a["framework"]["sha256"]
      abort "merge_toolchain: #{path}: another framework tarball (#{a["framework"]["sha256"]})"
    end
    merged["assets"]["framework"] = a["framework"]
  end
  (a["cli"] || {}).each { |plat, rec| (merged["assets"]["cli"] ||= {})[plat] = rec }
  (a["spinel"] || {}).each do |rev, by_plat|
    by_plat.each { |plat, rec| ((merged["assets"]["spinel"] ||= {})[rev] ||= {})[plat] = rec }
  end
  s = a["sqlite"] || {}
  next if s.empty?
  m = merged["assets"]["sqlite"] ||= {}
  abort "merge_toolchain: #{path}: SQLite key #{s["key"]}, another file has #{m["key"]}" if m["key"] && m["key"] != s["key"]
  m.merge!(s)
end
abort "merge_toolchain: no framework asset in #{inputs.join(", ")}" unless merged["assets"]["framework"]
merged["signing_keys"] = ((merged["signing_keys"] || []) + [key.public_to_pem]).uniq if key
json = JSON.pretty_generate(merged) + "\n"
File.write(out, json)
if key
  named = File.join(File.dirname(out), "toolchain-#{merged["version"]}.json")
  File.write(named, json)
  File.write("#{named}.sig", [key.sign(nil, json)].pack("m0") + "\n")
  puts "signed     #{named}"
end
plats = (merged["assets"]["cli"] || {}).keys.sort
puts "merged     #{out}: Rusp #{merged["version"]}, Spinel #{merged["spinel"].to_s[0, 12]} (#{merged["spinel_repo"]}), " \
     "command, Spinel and SQLite for #{plats.join(", ")}"
