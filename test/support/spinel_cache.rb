#!/usr/bin/env ruby
# frozen_string_literal: true

# Spinel with a cache of its builds, for the test suites. script/test puts
# a copy of the Spinel directory first as SPINEL (test/support/spinel_shim.rb:
# links to everything but `spinel`, which runs this file), so every build a
# suite asks for, through `rusp build` or straight from Spinel, goes through
# here:
#
#   spinel_cache.rb REAL_SPINEL ARGS...
#
# A binary build (-o) is keyed by a digest of what decides its output:
# Spinel itself (the binary and its runtime files), the arguments, the
# compiler's environment, and every file the program loads (Spinel's
# --dump-load-graph, with the contents), the --link archives and the
# --embed-file files. A build seen before is copied out of the cache with
# Spinel's output and exit status replayed: nothing is analysed or
# compiled. A failed build is cached too (a refusal's message is part of
# what some tests check).
#
# A program compiled in a random temporary directory embeds that path, so
# a build is kept under a second key with the working directory (and the
# source's directory) written as a placeholder only when the binary does
# not hold those paths; then the same app generated elsewhere hits too.
#
# Builds of one key wait for each other (flock), so suites running in
# parallel compile a shared app once.
#
# Settings (environment):
#   RUSP_TEST_BUILD_CACHE  the cache directory (default: tmp/test-builds of
#                          this checkout); "0" turns the cache off
#   RUSP_TEST_OPT          Spinel's -O level for a build that names none
#                          (script/test sets 0; unset: Spinel's default)
#   RUSP_TEST_SUITE        the suite's name in the build log
#   RUSP_TEST_CACHED_ONLY  1: a build the cache lacks fails at once (exit
#                          75) instead of compiling (script/test quick)
#   RUSP_TEST_BUILD_WRAP   a command prefix a real compile runs under (a
#                          shared machine's build-slot lock)
# Every build is logged as a JSON line in <cache>/builds.jsonl: suite,
# source, key, hit or miss, seconds.
require "digest"
require "fileutils"
require "json"
require "tmpdir"

module SpinelCache
  ROOT = File.expand_path("../..", __dir__)
  VERSION = "1"
  # Flags that take a value in the next argument.
  WITH_VALUE = %w[-o -I -D --link -O --file-prefix-map --ext-init --ext-entry --ext-class --ext --decisions-log].freeze
  # Flags whose run writes something other than a binary, or reports on
  # the run itself: passed straight to Spinel.
  PASS = %w[-c -S -E -e -v --version -h --help --print-build --dump-load-graph --emit-rbs --emit-types
            --emit-symbol-map --profile --ext-init --ext-entry --ext-class --ext --decisions-log --force].freeze
  # The compiler's environment.
  ENV_KEYS = %w[CC CFLAGS CPPFLAGS LDFLAGS SDKROOT MACOSX_DEPLOYMENT_TARGET].freeze
  # A failed build whose output says the machine failed (the C compiler or
  # linker crashed, a full disk, no memory): not kept.
  TRANSIENT = /clang|\bld: |\bcc1?: |No space left|Cannot allocate|Resource temporarily|Killed|signal/i

  module_function

  def cache_dir
    d = ENV["RUSP_TEST_BUILD_CACHE"].to_s
    d.empty? ? File.join(ROOT, "tmp/test-builds") : File.expand_path(d)
  end

  def run(real, args)
    return exec_real(real, args) unless cacheable?(args)

    args = with_opt(args)
    out_i = args.index("-o")
    out = File.expand_path(args[out_i + 1])
    src = source(args)
    return exec_real(real, args) if src.nil?

    files = load_graph(real, src, args)
    return exec_real(real, args) if files.empty?

    roots = [Dir.pwd, File.dirname(File.expand_path(src))].flat_map { |r| [r, (File.realpath(r) rescue r)] }
    roots = roots.uniq.reject { |r| r == "/" || ROOT.start_with?(r) }.sort_by { |r| -r.size }
    norm = args.dup
    norm[out_i + 1] = "@OUT@"
    abs_key = key(real, norm, files, [])
    rel_key = key(real, norm, files, roots)
    dir = cache_dir
    FileUtils.mkdir_p(dir)
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    cached_only = ENV["RUSP_TEST_CACHED_ONLY"] == "1"
    File.open(File.join(dir, "#{rel_key}.lock"), File::RDWR | File::CREAT, 0o644) do |lock|
      # (cached-only: a build another suite is compiling right now is not
      # cached yet; don't wait for it)
      unless lock.flock(cached_only ? File::LOCK_EX | File::LOCK_NB : File::LOCK_EX)
        warn "spinel-cache: not cached (RUSP_TEST_CACHED_ONLY; being compiled): #{src}"
        log(src, rel_key, false, t0, skipped: true)
        exit(75)
      end
      hit = [rel_key, abs_key].find { |k| File.exist?(File.join(dir, k, "status")) }
      if hit
        replay(File.join(dir, hit), out)
        log(src, hit, true, t0)
        finish(File.join(dir, hit))
      end
      if cached_only
        warn "spinel-cache: not cached (RUSP_TEST_CACHED_ONLY): #{src}"
        log(src, rel_key, false, t0, skipped: true)
        exit(75)
      end
      entry_key, status = build(real, args, out, roots, dir, rel_key, abs_key)
      log(src, entry_key, false, t0)
      finish(File.join(dir, entry_key)) if entry_key
      exit(status)
    end
  end

  def exec_real(real, args)
    exec(real, *args)
  end

  def cacheable?(args)
    # (--timing, SP_TIMING: rusp build reads the phases from Spinel's timing
    # lines; a cached build replays the ones its compile printed)
    return false if ENV["RUSP_TEST_BUILD_CACHE"] == "0"
    return false unless args.include?("-o")
    return false if %w[run irb].include?(args.first)

    args.none? { |a| PASS.include?(a) || PASS.include?(a.split("=", 2).first) }
  end

  # RUSP_TEST_OPT's level, unless the build names one (or is a debug build).
  def with_opt(args)
    lvl = ENV["RUSP_TEST_OPT"].to_s
    return args if lvl.empty? || args.any? { |a| a.start_with?("-O") || a == "--debug" || a == "-g" }

    args + ["-O", lvl]
  end

  # The program: the first argument that is neither a flag nor a flag's value.
  def source(args)
    i = 0
    while i < args.size
      a = args[i]
      if WITH_VALUE.include?(a)
        i += 2
        next
      end
      return a unless a.start_with?("-")

      i += 1
    end
    nil
  end

  # The files the program loads, as Spinel resolves them with the build's
  # -I roots and -D constants.
  def load_graph(real, src, args)
    q = [real, src, "--dump-load-graph"]
    args.each_with_index { |a, i| q << a << args[i + 1] if %w[-I -D].include?(a) }
    r, w = IO.pipe
    pid = Process.spawn(*q, out: w, err: File::NULL)
    w.close
    text = r.read
    r.close
    Process.wait(pid)
    return [] unless $?.success?

    text.scan(/^file \d+ (.+)$/).flatten
  end

  def key(real, args, files, roots)
    d = Digest::SHA256.new
    fix = ->(s) { roots.reduce(s) { |acc, r| acc.gsub(r, "@ROOT@") } }
    d << VERSION << "\0" << spinel_identity(real) << "\0"
    args.each { |a| d << fix.(a) << "\0" }
    ENV_KEYS.each { |k| d << k << "=" << ENV[k].to_s << "\0" }
    ENV.each { |k, v| d << k << "=" << v << "\0" if k.start_with?("SP_") && k != "SP_TIMING" }
    extra = []
    args.each_with_index do |a, i|
      extra << args[i + 1] if a == "--link" && File.file?(args[i + 1].to_s)
      extra << a.split("=", 2)[1] if a.start_with?("--embed-file=")
    end
    (files + extra).each do |f|
      d << fix.(f) << "\0"
      body = File.file?(f) ? File.binread(f) : "(missing)"
      d << (roots.empty? ? Digest::SHA256.digest(body) : Digest::SHA256.digest(fix.(body.b))) << "\0"
    end
    d.hexdigest[0, 32]
  end

  def spinel_identity(real)
    @spinel_identity ||= begin
      home = File.dirname(File.expand_path(real))
      parts = [File.realpath(real), File.size(real), File.mtime(real).to_i]
      Dir.glob(File.join(home, "{lib,include,builtins}/**/*")).sort.each do |f|
        parts << f << File.size(f) << File.mtime(f).to_i if File.file?(f)
      end
      Digest::SHA256.hexdigest(parts.join("\0"))
    end
  end

  # Runs Spinel; keeps its output, status and binary under the key that
  # fits: the placeholder key when the binary holds none of the roots.
  def build(real, args, out, roots, dir, rel_key, abs_key)
    tmp = Dir.mktmpdir("build", dir)
    so = File.join(tmp, "stdout")
    se = File.join(tmp, "stderr")
    # (RUSP_TEST_BUILD_WRAP: a command the compile runs under, such as a
    # shared machine's build-slot lock; a build served from the cache takes
    # no slot)
    wrap = ENV["RUSP_TEST_BUILD_WRAP"].to_s.split
    pid = Process.spawn(*wrap, real, *args, out: so, err: se)
    Process.wait(pid)
    st = $?.exitstatus || 1
    $stdout.write(File.binread(so))
    $stderr.write(File.binread(se))
    $stdout.flush
    $stderr.flush
    if $?.termsig # killed (a timeout, ^C): nothing to keep
      FileUtils.rm_rf(tmp)
      return [nil, 128 + $?.termsig]
    end
    File.write(File.join(tmp, "status"), st.to_s)
    bin = File.binread(out) if st.zero? && File.file?(out)
    if bin
      FileUtils.cp(out, File.join(tmp, "bin"), preserve: true)
    end
    text = File.binread(se) + File.binread(so)
    # a failure of the machine rather than of the program is not kept
    if bin.nil? && text.match?(TRANSIENT)
      FileUtils.rm_rf(tmp)
      return [nil, st]
    end
    k = bin && roots.none? { |r| bin.include?(r) } ? rel_key : abs_key
    k = rel_key if bin.nil? && roots.none? { |r| text.include?(r) }
    dest = File.join(dir, k)
    FileUtils.rm_rf(dest)
    File.rename(tmp, dest)
    [k, st]
  rescue SystemCallError
    FileUtils.rm_rf(tmp) if tmp
    [nil, st || 1]
  ensure
    # (a wrapper stopped while it waits, as a suite's timeout stops its
    # process group, leaves no half-made entry behind; a kept one was renamed)
    FileUtils.rm_rf(tmp) if tmp && File.exist?(tmp)
  end

  def replay(entry, out)
    $stdout.write(File.binread(File.join(entry, "stdout")))
    $stderr.write(File.binread(File.join(entry, "stderr")))
    bin = File.join(entry, "bin")
    return unless File.file?(bin)

    # a new file, not one overwritten in place (macOS can SIGKILL the next
    # launch of an executable rewritten under its code signature)
    File.delete(out) if File.exist?(out)
    FileUtils.mkdir_p(File.dirname(out))
    FileUtils.cp(bin, out)
    File.chmod(0o755, out)
  end

  def finish(entry)
    FileUtils.touch(entry) # (the last use: tmp/test-builds is pruned oldest first)
    exit(File.read(File.join(entry, "status")).to_i)
  end

  def log(src, key, hit, t0, skipped: false)
    line = { "t" => Time.now.to_i, "suite" => ENV["RUSP_TEST_SUITE"].to_s, "src" => src, "cwd" => Dir.pwd,
             "key" => key.to_s, "hit" => hit, "skipped" => skipped,
             "s" => (Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0).round(2) }
    File.open(File.join(cache_dir, "builds.jsonl"), "a") { |f| f.puts(JSON.generate(line)) }
  rescue SystemCallError
    nil
  end
end

SpinelCache.run(ARGV.shift, ARGV) if $PROGRAM_NAME == __FILE__
