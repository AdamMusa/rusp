# frozen_string_literal: true

# A Spinel directory whose `spinel` caches builds (test/support/spinel_cache.rb):
# tmp/spinel-shim/<the real directory's name>/ holds a link to each entry
# of the real Spinel directory (fluxpinel, lib/, builtins/, ...) and a
# `spinel` script that runs the cache in front of the real one. Rusp finds
# Fluxpinel, the runtime headers and the revision (the directory's name)
# next to SPINEL, so pointing SPINEL at the shim changes nothing else.
require "fileutils"

module SpinelShim
  ROOT = File.expand_path("../..", __dir__)

  module_function

  # The shim's spinel for the real one (made or refreshed as needed).
  def for(real)
    real = File.expand_path(real) # (the install's own `spinel`, often a link to bin/spinel)
    home = File.dirname(real)
    dir = File.join(ROOT, "tmp/spinel-shim", File.basename(home))
    FileUtils.mkdir_p(dir)
    Dir.children(home).each do |name|
      next if name == "spinel"

      link = File.join(dir, name)
      target = File.join(home, name)
      next if File.symlink?(link) && File.readlink(link) == target

      FileUtils.rm_f(link)
      File.symlink(target, link)
    end
    script = File.join(dir, "spinel")
    body = "#!/bin/sh\nexec ruby --disable-gems #{File.join(ROOT, "test/support/spinel_cache.rb").dump} #{real.dump} \"$@\"\n"
    unless File.exist?(script) && File.read(script) == body
      File.write(script + ".new", body)
      File.chmod(0o755, script + ".new")
      File.rename(script + ".new", script)
    end
    script
  end

  # The real Spinel directory behind a shim's (any other directory as it
  # is): for a test that packs or clones the directory itself, whose links
  # point outside it.
  def real_dir(dir)
    script = File.join(dir, "spinel")
    body = File.file?(script) && !File.symlink?(script) ? File.read(script) : ""
    real = body[/spinel_cache\.rb" ("(?:[^"\\]|\\.)*") "\$@"/, 1]
    real ? File.dirname(real.undump) : dir
  end
end
