#!/usr/bin/env ruby
# frozen_string_literal: true

# Checks that every program and shared library in the release assets runs
# on a stock machine: it may load only the system's own libraries, and no
# newer a system than the floor Rusp supports. Release CI runs it on each
# platform's assets before they are uploaded; a failure names the binary
# and what it needs.
#
#   ruby script/release_audit.rb [--max-glibc 2.28] [--min-macos 12.0] ASSET.tar.gz|DIR...
#
# Linux (readelf): NEEDED only glibc's libc, libm, libdl, libpthread, librt
# and the dynamic loader; no symbol version newer than GLIBC_<max-glibc>;
# no RPATH or RUNPATH. macOS (otool): libraries only under /usr/lib and
# /System; built for macOS <min-macos> or older (LC_BUILD_VERSION minos).
# Object files and static archives are compiled into an app on the user's
# machine and are not checked here.
require "fileutils"
require "open3"
require "rubygems/package"
require "tmpdir"
require "zlib"

LINUX_ALLOWED = %w[libc.so.6 libm.so.6 libdl.so.2 libpthread.so.0 librt.so.1
                   ld-linux-x86-64.so.2 ld-linux-aarch64.so.1].freeze
MAC_ALLOWED = %r{\A(/usr/lib/|/System/)}

max_glibc = "2.28"
min_macos = "12.0"
inputs = []
args = ARGV.dup
until args.empty?
  a = args.shift
  case a
  when "--max-glibc" then max_glibc = args.shift.to_s
  when "--min-macos" then min_macos = args.shift.to_s
  else inputs << a
  end
end
abort "usage: ruby script/release_audit.rb [--max-glibc V] [--min-macos V] ASSET.tar.gz|DIR..." if inputs.empty?

def run(*cmd)
  out, st = Open3.capture2e(*cmd)
  abort "release_audit: #{cmd.join(" ")} failed:\n#{out}" unless st.success?
  out
end

def ver(s)
  Gem::Version.new(s)
end

# :elf_exec, :elf_dyn, :macho_exec, :macho_dylib, or nil (not a program or
# shared library: text, an object file, an archive)
def kind(path)
  head = File.binread(path, 20).to_s.b
  return nil if head.bytesize < 20
  if head.start_with?("\x7FELF".b)
    type = head.getbyte(5) == 2 ? head[16, 2].unpack1("n") : head[16, 2].unpack1("v")
    return type == 2 ? :elf_exec : type == 3 ? :elf_dyn : nil
  end
  magic = head[0, 4].unpack1("V")
  return nil unless [0xfeedfacf, 0xfeedface].include?(magic)
  filetype = head[12, 4].unpack1("V")
  return filetype == 2 ? :macho_exec : filetype == 6 ? :macho_dylib : nil
end

def elf_report(path, max_glibc)
  needed = []
  paths = []
  run("readelf", "-dW", path).each_line do |l|
    needed << l[/\[(.+?)\]/, 1] if l.include?("(NEEDED)")
    paths << l[/\[(.+?)\]/, 1] if l.include?("(RPATH)") || l.include?("(RUNPATH)")
  end
  versions = run("readelf", "-VW", path).scan(/Name: (GLIBC_[0-9.]+)/).flatten.uniq
  others = run("readelf", "-VW", path).scan(/Name: ((?!GLIBC_)[A-Z][A-Z_]*_[0-9][0-9.]*)/).flatten.uniq
  floor = versions.map { |v| v.delete_prefix("GLIBC_") }.max_by { |v| ver(v) } || "-"
  bad = []
  (needed - LINUX_ALLOWED).each { |n| bad << "needs #{n}" }
  bad << "needs symbols of #{others.join(", ")}" unless others.empty?
  bad << "needs glibc #{floor} (newer than #{max_glibc})" if floor != "-" && ver(floor) > ver(max_glibc)
  paths.each { |p| bad << "has a search path #{p}" }
  ["#{needed.join(" ")}; glibc >= #{floor}", bad]
end

def macho_report(path, kind, min_macos)
  own = kind == :macho_dylib ? run("otool", "-D", path).lines[1].to_s.strip : ""
  libs = run("otool", "-L", path).lines.drop(1).map { |l| l.strip.sub(/ \(compatibility.*\z/, "") }
  libs.reject! { |l| l == own }
  load = run("otool", "-l", path)
  minos = load[/LC_BUILD_VERSION.*?minos ([0-9.]+)/m, 1] || load[/LC_VERSION_MIN_MACOSX.*?version ([0-9.]+)/m, 1] || "?"
  rpaths = load.scan(/cmd LC_RPATH.*?path (\S+)/m).flatten
  bad = []
  libs.reject { |l| l.match?(MAC_ALLOWED) }.each { |l| bad << "needs #{l}" }
  bad << "built for macOS #{minos} (newer than #{min_macos})" if minos == "?" || ver(minos) > ver(min_macos)
  rpaths.each { |p| bad << "has a search path #{p}" }
  ["#{libs.map { |l| File.basename(l) }.join(" ")}; macOS >= #{minos}", bad]
end

failed = []
count = 0
inputs.each do |input|
  Dir.mktmpdir("rusp-audit") do |dir|
    root = input
    if File.file?(input)
      root = dir
      Zlib::GzipReader.open(input) do |gz|
        Gem::Package::TarReader.new(gz).each do |e|
          next unless e.file?
          out = File.join(dir, e.full_name)
          FileUtils.mkdir_p(File.dirname(out))
          File.binwrite(out, e.read.to_s)
        end
      end
    end
    Dir.glob("**/*", base: root).sort.each do |rel|
      path = File.join(root, rel)
      next unless File.file?(path) && !File.symlink?(path)
      k = kind(path)
      next unless k
      count += 1
      summary, bad = k.to_s.start_with?("elf") ? elf_report(path, max_glibc) : macho_report(path, k, min_macos)
      name = "#{File.basename(input)}: #{rel}"
      puts "#{bad.empty? ? "ok  " : "FAIL"}  #{name}  (#{summary})"
      bad.each { |b| puts "        #{b}" }
      failed << name unless bad.empty?
    end
  end
end
abort "release_audit: no program or shared library in #{inputs.join(" ")}" if count.zero?
unless failed.empty?
  abort "release_audit: #{failed.size} of #{count} binaries need more than a stock system (FAIL above)"
end
puts "release_audit: all #{count} binaries load on a stock system (glibc #{max_glibc}+, macOS #{min_macos}+)"
