# The rusp gem installing its toolchain in `rusp check --fix` only, with
# stand-in assets (a few hundred KB of random bytes around tiny programs)
# served by a local HTTP server that counts requests and can drop
# connections (ports 11760-11769). The gem is this checkout's files as the
# gem ships them (rusp.gemspec's list), at version 9.9.9. No real Spinel,
# no compile:
#
#   - `rusp --version` and `rusp new` make no request and install nothing
#     (no SQLite, no Spinel, no gem); `rusp new` lists no auth routes and
#     its next steps are `cd`, `rusp server`; a db:
#     task in the new app stops at once with one line, "... is not
#     installed: run `rusp check --fix`", exit 1, no backtrace; `rusp check
#     --fix` in the app downloads Spinel, SQLite and the language server,
#     each with one line saying what, how big and why, its progress bar on
#     a terminal, dropped connections tried again (resuming with a Range
#     request); `rusp new --database postgresql` installs no gem either (a
#     db: task stops with Bundler's advice);
#   - a Spinel download that keeps failing is never followed silently by a
#     build: without a terminal both commands are printed; on one, the
#     choice is offered and a source build shows its stages;
#   - an asset that does not match the gem's checksum is refused, with a
#     hint, and nothing half installed is left;
#   - after `gem install`, one `rusp check --fix` outside any app installs
#     everything a new app needs (Spinel, SQLite, the language server, Rusp's
#     C for Fluxpinel); then `rusp new`, a db: task and `rusp server` run
#     with no request and no "run `rusp check --fix`" stop;
#   - `rusp lsp` downloads nothing: without the language server it stops
#     with the `rusp check --fix` line on stderr (its stdout is the
#     editor's LSP channel); `rusp check --fix` downloads it once (never
#     compiles it).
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
  # every request the server got, by asset name
  REQUESTS = []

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

  # The gem's files (rusp.gemspec's list), at version V, Spinel pinned to REV.
  def self.gem_files
    spec = Gem::Specification.load(File.join(ROOT, "rusp.gemspec"))
    spec.files.each do |f|
      dest = File.join(GEM, f)
      FileUtils.mkdir_p(File.dirname(dest))
      FileUtils.cp(File.join(ROOT, f), dest, preserve: true)
    end
    rb = File.join(GEM, "lib/rusp.rb")
    File.write(rb, File.read(rb).sub(/^(\s*VERSION = ")[^"]+"/) { "#{$1}#{V}\"" })
    File.write(File.join(GEM, "SPINEL_VERSION"), "#{REV}\nhttps://github.com/AdamMusa/spinel\n")
  end

  # A stand-in rusp_pg gem (an integration with nothing in it).
  def self.fake_adapter_gem(name)
    Dir.mktmpdir do |d|
      File.write(File.join(d, "integration.rusp"), "name #{name.delete_prefix("rusp_")}\nsummary stand-in\ndatabase no\n")
      spec = Gem::Specification.new do |g|
        g.name = name
        g.version = V
        g.summary = "stand-in"
        g.authors = ["test"]
        g.files = ["integration.rusp"]
        g.require_paths = ["."]
      end
      Dir.chdir(d) { FileUtils.mv(Gem::Package.build(spec), File.join(ASSETS, "#{name}-#{V}.gem")) }
    end
  end

  def self.setup
    FileUtils.mkdir_p([GEM, ASSETS])
    gem_files
    noise = ->(n) { Random.new(n).bytes(300_000) }
    # a source build that only says its stages and puts a Spinel in place
    build = <<~SH
      #!/bin/sh
      for s in clone deps spinel fluxpinel; do echo "::rusp-stage $s" >&2; echo "working on $s" >&2; sleep 1; done
      mkdir -p "$2/#{REV}/bin" && printf '#!/bin/sh\\necho spinel\\n' > "$2/#{REV}/spinel" && cp "$2/#{REV}/spinel" "$2/#{REV}/bin/fluxpinel"
      chmod +x "$2/#{REV}/spinel" "$2/#{REV}/bin/fluxpinel"
      echo "$2/#{REV}/spinel"
    SH
    File.write(File.join(GEM, "cli/spinel_install.sh"), build)
    tc = { "version" => V, "spinel" => REV, "spinel_repo" => "https://github.com/AdamMusa/spinel", "assets" => {
      "spinel" => { REV => { PLAT => tar("spinel-#{REV}-#{PLAT}.tar.gz", "spinel" => [0o755, "#!/bin/sh\necho 'spinel unreleased (#{REV[0, 12]}) [stand-in]'\n"],
                                         "bin/spinel" => [0o755, "#!/bin/sh\necho 'spinel unreleased (#{REV[0, 12]}) [stand-in]'\n"],
                                         "bin/fluxpinel" => [0o755, "#!/bin/sh\n"], "noise" => [0o644, noise.(3)]) } },
      "sqlite" => { "key" => "0123456789abcdef", PLAT => tar("sqlite-0123456789abcdef-#{PLAT}.tar.gz",
                                                             "librusp_sqlite3.a" => [0o644, noise.(4)], "nofts/librusp_sqlite3.a" => [0o644, "x"],
                                                             "librusp_sqlite3.dylib" => [0o644, "x"], "librusp_sqlite3.so" => [0o644, "x"],
                                                             # (build.sh's stamps, as the release asset has them)
                                                             "librusp_sqlite3.a.stamp" => [0o644, "s"], "nofts/librusp_sqlite3.a.stamp" => [0o644, "s"],
                                                             "stamp.shared" => [0o644, "s"]) },
      "lsp" => { PLAT => tar("rusp-lsp-#{V}-#{PLAT}.tar.gz", RuspInstaller.exe("rusp-lsp") => [0o755, "#!/bin/sh\necho \"stand-in lsp $*\"\n"],
                             "noise" => [0o644, noise.(5)]) }
    } }
    File.write(File.join(GEM, "installer/toolchain.json"), JSON.pretty_generate(tc))
    fake_adapter_gem("rusp_pg")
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
    REQUESTS << name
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
    gems = File.join(home, "gems")
    { "HOME" => home, "RUSP_TOOLCHAIN_URL" => "http://127.0.0.1:#{PORT}", "SPINEL" => nil, "RUSP_CACHE_DIR" => nil,
      "RUSP_SPINEL_CACHE" => nil, "XDG_CACHE_HOME" => nil, "LANG" => "en_US.UTF-8", "LC_ALL" => nil, "NO_COLOR" => "1",
      "RUBYOPT" => nil, "RUBYLIB" => nil, "BUNDLE_GEMFILE" => nil, "GEM_HOME" => gems, "GEM_PATH" => gems,
      "RUSP_GEM_PATH" => nil, "PATH" => "#{File.dirname(RbConfig.ruby)}:/usr/bin:/bin:/usr/sbin:/sbin" }.merge(extra)
  end

  def self.home(n)
    h = File.join(WORK, "home-#{n}")
    FileUtils.mkdir_p(h)
    h
  end

  def self.cache(h) = File.join(h, ".cache", "rusp", V)
  def self.spinels(h) = File.join(h, ".cache", "rusp", "spinel")

  def self.rusp(h, *args, extra: {}, dir: h)
    out, st = Open3.capture2e(env(h, extra), RbConfig.ruby, File.join(GEM, "exe/rusp"), *args, chdir: dir)
    [out.force_encoding("UTF-8"), st]
  end

  # Runs the launcher on a pseudo-terminal, answering each prompt in turn.
  def self.rusp_tty(h, *args, answers: [], extra: {})
    out = +""
    PTY.spawn(env(h, extra), RbConfig.ruby, File.join(GEM, "exe/rusp"), *args, chdir: h) do |r, w, pid|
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

  def test_a_version_and_new_download_nothing_check_fix_installs_everything
    h = Inst.home("a")
    out, st = Inst.rusp(h, "--version")
    assert st.success?, out
    assert_match(/\ARusp 9\.9\.9 \(verified with Spinel abcdef012345\)\ndone in \d+ms\n\z/, out)
    refute File.exist?(File.join(h, ".cache")), "--version downloads nothing"
    Inst::REQUESTS.clear
    out, st = Inst.rusp(h, "new", "demo")
    assert st.success?, out
    assert_empty Inst::REQUESTS, "rusp new makes no request"
    refute_match "Downloading", out
    refute_match "Installing", out
    refute File.exist?(File.join(Inst.cache(h), "sqlite")), "rusp new downloads no SQLite"
    refute File.exist?(Inst.spinels(h)), "rusp new downloads no Spinel"
    refute File.exist?(File.join(Inst.cache(h), "fluxpinel")), "rusp new compiles nothing"
    # no auth routes listed (`rusp routes` shows them); no bin/setup
    refute_match(/sign_up|sign_in|sign_out/, out, "rusp new lists no auth routes")
    assert_match "mount Rusp::Auth => \"/\"", File.read(File.join(h, "demo/config/routes.rb")), "the routes are written (the authentication engine's mount)"
    assert_match "create  app/models/user.rb", out, "the file-creation lines stay"
    refute File.exist?(File.join(h, "demo/bin/setup")), "no bin/setup"
    refute_match "bin/setup", out
    assert_match(/Next steps ─+╮\n +│  cd demo +│\n +│  rusp server +│\n +╰─+╯\n/, out, "the next steps: cd, rusp server")
    # a db: task before `rusp check --fix`: one line, exit 1, nothing done
    app = File.join(h, "demo")
    out, st = Inst.rusp(h, "db:create", dir: app)
    refute st.success?, out
    assert_match(/^rusp: Spinel abcdef01 is not installed: run `rusp check --fix`$/, out)
    refute_match(/\.rb:\d+:in /, out, "no backtrace")
    assert_empty Inst::REQUESTS, "db:create makes no request"
    refute File.exist?(Inst.spinels(h)), "db:create downloads no Spinel"
    refute File.exist?(File.join(app, "tmp/rusp")), "no partial work"
    # `rusp check --fix` installs everything the app needs
    Inst::RULES["sqlite-0123456789abcdef-#{Inst::PLAT}.tar.gz"] = [:partial, 1]
    out, = Inst.rusp(h, "check", "--fix", dir: app)
    assert_match(/^Downloading Spinel abcdef012345 with Fluxpinel \(\d+ KB\): rusp check --fix needs it/, out)
    assert_match(/^Downloading SQLite for #{Inst::PLAT} \(\d+ KB\): the app's database is SQLite$/, out)
    assert_match(/SQLite: .*retrying \(2\/3\)/, out)
    assert_match(/✓ SQLite: downloaded, sha256 verified \(no compile\) \(\d+ KB in [\d.]+s\)/, out)
    refute_match(/downloading SQLite/, out, "one line before the download, not two")
    assert File.exist?(File.join(Inst.spinels(h), Inst::REV, "bin/fluxpinel")), out
    assert File.exist?(File.join(Inst.cache(h), "sqlite/librusp_sqlite3.a")), out
    refute_empty Dir.glob(File.join(Inst.cache(h), "lsp", "rusp-lsp-*", "rusp-lsp")), "the Gemfile's rusp_lsp: the language server too"
    assert_empty Dir.glob(File.join(Inst.cache(h), "**/*.tmp-*")), "no scratch directory left"
    # installed: a second app downloads nothing, and --fix again neither
    Inst::REQUESTS.clear
    out, st = Inst.rusp(h, "new", "demo2")
    assert st.success?, out
    out, = Inst.rusp(h, "check", "--fix", dir: app)
    refute_match "Downloading", out
    assert_empty Inst::REQUESTS
  end

  def test_b_new_postgresql_installs_no_gem_and_no_sqlite
    h = Inst.home("b")
    url = { "RUSP_TOOLCHAIN_URL" => "file://#{Inst::ASSETS}" }
    out, st = Inst.rusp(h, "new", "pgapp", "--database", "postgresql", extra: url)
    assert st.success?, out
    refute_match "Installing", out
    refute_match "bundle install", out, "the next steps are cd and rusp server"
    assert_match(/│  rusp server +│/, out)
    refute File.directory?(File.join(h, "gems/gems/rusp_pg-9.9.9")), "rusp new installs no gem"
    gemfile = File.read(File.join(h, "pgapp/Gemfile"))
    assert_match(/\Asource "https:\/\/rubygems\.org"\n/, gemfile, "bundle install needs a source")
    assert_match "gem \"rusp_pg\", \"9.9.9\"", gemfile, "Rusp's own gems at its version (prereleases resolve)"
    refute_match "SQLite", out
    refute File.exist?(File.join(Inst.cache(h), "sqlite")), "no SQLite for a PostgreSQL app"
    refute File.exist?(Inst.spinels(h)), "no Spinel"
    # a command that needs the gem stops with Bundler's advice, no backtrace, and installs nothing
    out, st = Inst.rusp(h, "db:migrate", extra: url, dir: File.join(h, "pgapp"))
    refute st.success?, out
    assert_match "Could not find gem 'rusp_pg (= 9.9.9)' in locally installed gems (the app's database is PostgreSQL)", out
    assert_match "Run `bundle install` in #{File.realpath(File.join(h, "pgapp"))} to install missing gems, or `rusp check --fix`", out
    refute_match(/\.rb:\d+:in /, out, "no backtrace")
    refute File.directory?(File.join(h, "gems/gems/rusp_pg-9.9.9")), "nothing installed"
    refute File.exist?(Inst.spinels(h)), "it stops before anything is downloaded"
    # `rusp check --fix` installs the gem (and no SQLite)
    out, = Inst.rusp(h, "check", "--fix", extra: url, dir: File.join(h, "pgapp"))
    assert_match "Installing rusp_pg 9.9.9", out
    assert File.directory?(File.join(h, "gems/gems/rusp_pg-9.9.9")), out
    refute File.exist?(File.join(Inst.cache(h), "sqlite/librusp_sqlite3.a")), "no SQLite for a PostgreSQL app"
  end

  def test_b2_on_a_terminal_the_progress_bar
    h = Inst.home("b2")
    Inst::RULES["spinel-#{Inst::REV}-#{Inst::PLAT}.tar.gz"] = [:reset, 1]
    out = Inst.rusp_tty(h, "check", "--fix", extra: { "RUSP_DOWNLOAD_RATE" => "400000" })
    assert_match(/\r\e\[2K  Spinel abcdef012345  \d+ KB  \[█+░*\] +\d+%  [\d.]+ (KB|MB)\/s/, out)
    assert_match(/Spinel.*retrying \(2\/3\)/, out)
    assert_match "✓ Spinel abcdef012345 with Fluxpinel: downloaded, sha256 verified", out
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
    assert_match(/^(done in|failed after) /, out)
  end

  def test_e_a_tampered_asset_is_refused_with_a_hint
    h = Inst.home("e")
    bad = File.join(Inst::WORK, "bad")
    FileUtils.mkdir_p(bad)
    Dir.glob(File.join(Inst::ASSETS, "*")).each { |f| FileUtils.cp(f, bad) }
    File.open(File.join(bad, "sqlite-0123456789abcdef-#{Inst::PLAT}.tar.gz"), "r+b") { |f| f.seek(100) && f.write("x") }
    out, st = Inst.rusp(h, "new", "demo")
    assert st.success?, out
    out, st = Inst.rusp(h, "check", "--fix", extra: { "RUSP_TOOLCHAIN_URL" => "file://#{bad}" }, dir: File.join(h, "demo"))
    refute st.success?, out
    assert_match(/rusp: could not download SQLite: .*sha256 \h+ does not match/, out)
    assert_match "The file is not the one this gem expects", out
    refute File.exist?(File.join(Inst.cache(h), "sqlite/librusp_sqlite3.a")), "nothing half installed"
  end

  def test_g_one_check_fix_outside_an_app_then_new_and_server_just_work
    h = Inst.home("g")
    fix, = Inst.rusp(h, "check", "--fix")
    assert_match(/^Downloading Spinel abcdef012345 with Fluxpinel/, fix)
    assert_match(/^Downloading SQLite for #{Inst::PLAT} \(\d+ KB\): a new app's database is SQLite \(the default\)$/, fix)
    assert_match(/^Downloading the language server, rusp-lsp/, fix)
    assert_match(/Fluxpinel: Rusp's C (compiled|not compiled ahead)/, fix, "Rusp's C for Fluxpinel, with a scratch app")
    assert File.exist?(File.join(Inst.spinels(h), Inst::REV, "bin/fluxpinel")), fix
    %w[librusp_sqlite3.a nofts/librusp_sqlite3.a].each { |f| assert File.exist?(File.join(Inst.cache(h), "sqlite", f)), f }
    refute_empty Dir.glob(File.join(Inst.cache(h), "fluxpinel", "*")), "the Fluxpinel cache is there"
    assert_empty Dir.glob(File.join(h, "warm")), "the scratch app is not left in the working directory"
    Inst::REQUESTS.clear
    out, st = Inst.rusp(h, "new", "demo")
    assert st.success?, out
    app = File.join(h, "demo")
    out, st = Inst.rusp(h, "db:create", dir: app)
    assert st.success?, out
    refute_match "rusp check --fix", out, "nothing is missing"
    refute_match "Downloading", out
    # rusp server starts (the stand-in interpreter exits at once): no stop, no download
    r, w = IO.pipe
    pid = Process.spawn(Inst.env(h), RbConfig.ruby, File.join(Inst::GEM, "exe/rusp"), "server", "-p", (Inst::PORT + 20).to_s,
                        chdir: app, out: w, err: w, pgroup: true)
    w.close
    sleep 6
    Process.kill("TERM", -pid) rescue nil
    Process.wait(pid) rescue nil
    out = r.read.force_encoding("UTF-8")
    assert_match "=> Booting Rusp", out
    refute_match "is not installed", out
    refute_match "Downloading", out
    assert_empty Inst::REQUESTS, "new, db:create and server make no request"
  end

  def test_f_lsp_is_installed_by_check_fix_only
    h = Inst.home("f")
    # not installed: one line on stderr, nothing on stdout (the editor's LSP channel), no request
    Inst::REQUESTS.clear
    out, err, st = Open3.capture3(Inst.env(h), RbConfig.ruby, File.join(Inst::GEM, "exe/rusp"), "lsp", "--check", ".", chdir: h)
    refute st.success?, out + err
    assert_empty out
    assert_match(/^rusp: The language server \(rusp-lsp 9\.9\.9\) is not installed: run `rusp check --fix`$/, err.force_encoding("UTF-8"))
    assert_empty Inst::REQUESTS, "rusp lsp downloads nothing"
    # `rusp check --fix` (outside an app: Spinel and the language server) downloads it, never compiles it
    Inst::RULES["rusp-lsp-#{Inst::V}-#{Inst::PLAT}.tar.gz"] = [:partial, 1]
    fix, = Inst.rusp(h, "check", "--fix")
    assert_match(/^Downloading the language server, rusp-lsp \(\d+ KB\): rusp check --fix$/, fix)
    assert_match(/rusp-lsp: .*retrying \(2\/3\)/, fix)
    assert_match "rusp-lsp: downloaded, sha256 verified (no compile)", fix
    refute_match "compiling the language server", fix
    out, err, st = Open3.capture3(Inst.env(h), RbConfig.ruby, File.join(Inst::GEM, "exe/rusp"), "lsp", "--check", ".", chdir: h)
    err = err.force_encoding("UTF-8")
    assert st.success?, out + err
    assert_match(/\Astand-in lsp --cli .* --home \S*#{Regexp.escape(File.basename(File.dirname(Inst::GEM)))}\/gem --version #{Inst::V} --cache \S+\/lsp --check \.\n/, out, "stdout: the server's alone")
    refute_match "Downloading", err
    # the next start from the editor execs the recorded server before the command loads
    assert File.file?(File.join(Inst.cache(h), "lsp/launch.txt"))
    out, err, st = Open3.capture3(Inst.env(h), RbConfig.ruby, File.join(Inst::GEM, "exe/rusp"), "lsp", "--stdio", chdir: h)
    assert st.success?, out + err
    assert_match(/\Astand-in lsp --cli .* --version #{Inst::V} --cache \S+ --stdio\n\z/, out)
    assert_empty err
    # installed: --build prints where it is
    out, err, st = Open3.capture3(Inst.env(h), RbConfig.ruby, File.join(Inst::GEM, "exe/rusp"), "lsp", "--build", chdir: h)
    assert st.success?, out + err
    refute_match "Downloading", out + err
    bin = out.lines.first.to_s.strip
    assert bin.start_with?(File.join(Inst.cache(h), "lsp", "rusp-lsp-")), out
    assert File.executable?(bin), bin
  end
end
