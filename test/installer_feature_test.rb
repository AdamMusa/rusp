# The gem's launcher setting Rusp up, with stand-in assets (a few hundred
# KB of random bytes around tiny programs) served by a local HTTP server
# that can drop connections (ports 11760-11769). No Spinel, no compile:
#
#   - a command run before the setup says what it needs and how big; on a
#     terminal it offers the download, shows each asset's progress bar,
#     verifies and installs it, then runs the command;
#   - dropped connections are tried again (resuming with a Range request);
#   - a Spinel download that keeps failing is never followed silently by a
#     build: without a terminal both commands are printed; on one, the
#     choice is offered and a source build shows its stages;
#   - an asset that does not match the gem's checksum is refused, with a
#     hint, and nothing half installed is left.
#
#   ruby test/installer_feature_test.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"
require "json"
require "digest"
require "socket"
require "pty"
require "zlib"
require "rubygems/package"

ROOT = File.expand_path("..", __dir__)
require File.join(ROOT, "installer/rusp_installer")

module Inst
  WORK = Dir.mktmpdir("rusp-installer")
  GEM = File.join(WORK, "gem")
  ASSETS = File.join(WORK, "assets")
  PORT = (11_760..11_769).find do |p|
    TCPServer.new("127.0.0.1", p).close
    true
  rescue SystemCallError
    false
  end
  REV = "abcdef0123456789abcdef0123456789abcdef01"
  V = "9.9.9"
  PLAT = RuspInstaller.platform
  # name => what the server does: [:reset, n] drops the first n connections,
  # [:partial, n] sends half the file then drops, n times; :always drops all
  RULES = {}

  def self.tar(name, files)
    path = File.join(ASSETS, name)
    File.open(path, "wb") do |f|
      gz = Zlib::GzipWriter.new(f)
      Gem::Package::TarWriter.new(gz) do |t|
        files.each { |n, (mode, body)| t.add_file_simple(n, mode, body.bytesize) { |io| io.write(body) } }
      end
      gz.close
    end
    { "name" => name, "url" => "https://example.invalid/#{name}", "size" => File.size(path), "sha256" => Digest::SHA256.file(path).hexdigest }
  end

  def self.setup
    FileUtils.mkdir_p([File.join(GEM, "exe"), File.join(GEM, "installer"), ASSETS])
    FileUtils.cp(File.join(ROOT, "exe/rusp"), File.join(GEM, "exe/rusp"))
    FileUtils.cp(File.join(ROOT, "installer/rusp_installer.rb"), File.join(GEM, "installer/rusp_installer.rb"))
    noise = ->(n) { Random.new(n).bytes(300_000) }
    # a source build that only says its stages and puts a Spinel in place
    build = <<~SH
      #!/bin/sh
      for s in clone deps spinel fluxpinel; do echo "::rusp-stage $s" >&2; echo "working on $s" >&2; sleep 1; done
      mkdir -p "$2/#{REV}/bin" && printf '#!/bin/sh\\necho spinel\\n' > "$2/#{REV}/spinel" && cp "$2/#{REV}/spinel" "$2/#{REV}/bin/fluxpinel"
      chmod +x "$2/#{REV}/spinel" "$2/#{REV}/bin/fluxpinel"
      echo "$2/#{REV}/spinel"
    SH
    fw = { "lib/rusp.rb" => [0o644, "module Rusp\n  VERSION = \"#{V}\"\nend\n"], "cli/spinel_install.sh" => [0o755, build], "noise" => [0o644, noise.(1)] }
    Dir.mktmpdir do |d| # the SQLite key of that framework (it has no vendor/sqlite)
      @key = RuspInstaller.sqlite_key(d)
    end
    tc = { "version" => V, "spinel" => REV, "spinel_repo" => "https://github.com/AdamMusa/spinel", "assets" => {
      "framework" => tar("rusp-framework-#{V}.tar.gz", fw),
      "cli" => { PLAT => tar("rusp-cli-#{V}-#{PLAT}.tar.gz", "rusp" => [0o755, "#!/bin/sh\necho \"fake rusp: $*\"\n"], "noise" => [0o644, noise.(2)]) },
      "spinel" => { REV => { PLAT => tar("spinel-#{REV}-#{PLAT}.tar.gz", "spinel" => [0o755, "#!/bin/sh\necho spinel\n"],
                                         "bin/fluxpinel" => [0o755, "#!/bin/sh\n"], "noise" => [0o644, noise.(3)]) } },
      "sqlite" => { "key" => @key, PLAT => tar("sqlite-#{@key}-#{PLAT}.tar.gz", "librusp_sqlite3.a" => [0o644, noise.(4)]) }
    } }
    File.write(File.join(GEM, "installer/toolchain.json"), JSON.pretty_generate(tc))
    serve
  end

  def self.serve
    srv = TCPServer.new("127.0.0.1", PORT)
    Thread.new do
      loop do
        c = srv.accept
        Thread.new(c) { |s| answer(s) }
      end
    end
  end

  def self.answer(s)
    req = s.gets.to_s
    headers = {}
    while (l = s.gets) && l != "\r\n"
      k, v = l.split(":", 2)
      headers[k.downcase] = v.to_s.strip
    end
    name = req.split(" ")[1].to_s.delete_prefix("/")
    path = File.join(ASSETS, name)
    rule = RULES[name]
    if rule == :always || (rule.is_a?(Array) && rule[0] == :reset && rule[1] > 0)
      rule[1] -= 1 if rule.is_a?(Array)
      s.setsockopt(Socket::SOL_SOCKET, Socket::SO_LINGER, [1, 0].pack("ii")) # a reset, not a clean close
      return s.close
    end
    return s.write("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n") && s.close unless File.file?(path)
    body = File.binread(path)
    from = headers["range"].to_s[/bytes=(\d+)-/, 1].to_i
    status = from > 0 ? "206 Partial Content" : "200 OK"
    part = body.byteslice(from..)
    s.write("HTTP/1.1 #{status}\r\nContent-Length: #{part.bytesize}\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n")
    if rule.is_a?(Array) && rule[0] == :partial && rule[1] > 0
      rule[1] -= 1
      s.write(part.byteslice(0, part.bytesize / 2))
      s.setsockopt(Socket::SOL_SOCKET, Socket::SO_LINGER, [1, 0].pack("ii"))
      return s.close
    end
    s.write(part)
    s.close
  rescue SystemCallError, IOError
    nil
  end

  def self.env(home, extra = {})
    { "HOME" => home, "RUSP_TOOLCHAIN_URL" => "http://127.0.0.1:#{PORT}", "SPINEL" => nil, "RUSP_CACHE_DIR" => nil,
      "RUSP_SPINEL_CACHE" => nil, "XDG_CACHE_HOME" => nil, "LANG" => "en_US.UTF-8", "LC_ALL" => nil, "NO_COLOR" => "1",
      "RUBYOPT" => nil, "RUBYLIB" => nil, "BUNDLE_GEMFILE" => nil }.merge(extra)
  end

  def self.home(n)
    h = File.join(WORK, "home-#{n}")
    FileUtils.mkdir_p(h)
    h
  end

  def self.cache(h) = File.join(h, ".cache", "rusp", V)
  def self.spinels(h) = File.join(h, ".cache", "rusp", "spinel")

  def self.rusp(h, *args, extra: {})
    out, st = Open3.capture2e(env(h, extra), RbConfig.ruby, File.join(GEM, "exe/rusp"), *args, chdir: WORK)
    [out.force_encoding("UTF-8"), st]
  end

  # Runs the launcher on a pseudo-terminal, answering each prompt in turn.
  def self.rusp_tty(h, *args, answers: [], extra: {})
    out = +""
    PTY.spawn(env(h, extra), RbConfig.ruby, File.join(GEM, "exe/rusp"), *args, chdir: WORK) do |r, w, pid|
      pending = answers.dup
      begin
        loop do
          ready = IO.select([r], nil, nil, 60)
          break unless ready
          out << r.readpartial(4096)
          if out.scan(/\[[YR]\/[nb]\/?q?\] \z|\[Y\/n\] \z|\[R\/b\/q\] \z/).any? && !pending.empty?
            w.write(pending.shift + "\n")
          end
        end
      rescue Errno::EIO, EOFError
        nil
      end
      Process.wait(pid)
    end
    out.force_encoding("UTF-8")
  end
end

if Inst::PORT && !Inst::PLAT.empty?
  Inst.setup
  Minitest.after_run { FileUtils.rm_rf(Inst::WORK) }
end

class InstallerTest < Minitest::Test
  i_suck_and_my_tests_are_order_dependent!

  def setup
    skip "no free port in 11760-11769, or no assets for this platform" if Inst::PORT.nil? || Inst::PLAT.empty?
    Inst::RULES.clear
  end

  def test_a_without_a_terminal_it_says_what_is_needed
    h = Inst.home("a")
    out, st = Inst.rusp(h, "new", "demo")
    refute st.success?
    assert_match(/Rusp 9\.9\.9 needs its toolchain \(Spinel compiler, framework, rusp command, SQLite: \d+(\.\d)? (MB|KB), downloaded once into ~\/\.cache\/rusp\)/, out)
    assert_match "rusp check --fix", out
    refute File.exist?(Inst.cache(h)), "nothing downloaded"
  end

  def test_b_on_a_terminal_it_offers_the_download_then_runs_the_command
    h = Inst.home("b")
    Inst::RULES["rusp-framework-#{Inst::V}.tar.gz"] = [:partial, 1]
    Inst::RULES["rusp-cli-#{Inst::V}-#{Inst::PLAT}.tar.gz"] = [:reset, 1]
    out = Inst.rusp_tty(h, "new", "demo", answers: ["y"], extra: { "RUSP_DOWNLOAD_RATE" => "400000" })
    assert_match "Download now? [Y/n]", out
    assert_match(/\r\e\[2K  framework 9\.9\.9  \d+ KB  \[█+░*\] +\d+%  [\d.]+ (KB|MB)\/s/, out)
    assert_match(/framework 9\.9\.9: .*retrying \(2\/3\)/, out)
    assert_match(/rusp command 9\.9\.9: .*retrying \(2\/3\)/, out)
    assert_match(/✓ framework 9\.9\.9: downloaded, sha256 verified, installed in .* \(\d+ KB in [\d.]+s\)/, out)
    assert_match(/✓ Spinel abcdef012345 with Fluxpinel: downloaded, sha256 verified/, out)
    assert_match "✓ SQLite: downloaded, sha256 verified (no compile)", out
    assert_match(/✓ Rusp 9\.9\.9 is set up: [\d.]+ (KB|MB) downloaded and verified in [\d.]+s/, out)
    assert_match "fake rusp: new demo", out, "the command runs once Rusp is set up"
    assert File.exist?(File.join(Inst.cache(h), "framework/lib/rusp.rb"))
    assert_empty Dir.glob(File.join(Inst.cache(h), "**/*.tmp-*")), "no scratch directory left"
  end

  def test_c_a_spinel_download_that_keeps_failing_is_not_followed_by_a_build
    h = Inst.home("c")
    Inst::RULES["spinel-#{Inst::REV}-#{Inst::PLAT}.tar.gz"] = :always
    out, st = Inst.rusp(h, "check", "--fix")
    refute st.success?
    assert_match(/retrying \(2\/3\).*\n.*retrying \(3\/3\)/m, out)
    assert_match(/rusp: could not download Spinel abcdef012345: .*\(3 attempts\)/, out)
    assert_match "Check the network connection", out
    assert_match "rusp check --fix --build-spinel", out
    refute_match "Building Spinel", out
    assert_empty Dir.glob(File.join(Inst.spinels(h), "*")).reject { |f| f.end_with?(".log") }, "nothing half installed"
  end

  def test_d_on_a_terminal_the_choice_and_a_staged_source_build
    h = Inst.home("d")
    Inst::RULES["spinel-#{Inst::REV}-#{Inst::PLAT}.tar.gz"] = :always
    out = Inst.rusp_tty(h, "check", "--fix", answers: %w[r b])
    assert_equal 2, out.scan("[r]etry download / [b]uild Spinel from source (~10 min, needs gcc, make, libffi-dev, pkg-config) / [q]uit").size, out
    assert_match(/Building Spinel abcdef012345 from source/, out)
    ["Cloning AdamMusa/spinel", "Building the runtime", "Building Spinel (make)", "Building Fluxpinel"].each do |s|
      assert_match(/✓ #{Regexp.escape(s)}.* \(\d+s\)/, out)
    end
    assert_match "Spinel abcdef012345 with Fluxpinel: built from source", out
  end

  def test_e_a_tampered_framework_is_refused_with_a_hint
    h = Inst.home("e")
    bad = File.join(Inst::WORK, "bad")
    FileUtils.mkdir_p(bad)
    Dir.glob(File.join(Inst::ASSETS, "*")).each { |f| FileUtils.cp(f, bad) }
    File.open(File.join(bad, "rusp-framework-#{Inst::V}.tar.gz"), "r+b") { |f| f.seek(100) && f.write("x") }
    out, st = Inst.rusp(h, "check", "--fix", "--from", bad)
    refute st.success?
    assert_match(/rusp: could not install the Rusp 9\.9\.9 framework: .*sha256 \h+ does not match/, out)
    assert_match "The file is not the one this gem expects", out
    refute File.exist?(File.join(Inst.cache(h), "framework")), "nothing half installed"
  end
end
