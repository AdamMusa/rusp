# The rusp gem end to end, offline: every release asset built for this
# machine (script/release_toolchain.rb) into a scratch directory, the gem
# built (it must stay under 100 KB: the launcher only) and installed into a
# scratch GEM_HOME with that toolchain.json, a scratch HOME, no SPINEL, a
# PATH of that bin/ and the system tools. Then:
#
#   - before --fix: --version and help answer, check reports, new refuses;
#   - `rusp check --fix` with RUSP_TOOLCHAIN_URL=file://... installs the
#     framework, the prebuilt command and Spinel, each checked, no compile;
#   - `rusp new`, a scaffold, `rusp build`, the binary serving / and /posts
#     (ports 10240-10249), `rusp server` serving /, none of them compiling
#     SQLite (the prebuilt libraries are used: their files never change);
#   - a tampered rusp-cli asset is refused and the command compiled instead;
#   - a platform with no assets falls back to building (its Spinel is the
#     one installed above, copied, unless RUSP_TEST_FULL=1: then Spinel is
#     built from a file clone of the local checkout too, tens of minutes).
#
#   ruby test/gem_install_feature_test.rb
#   RUSP_TEST_ASSETS=DIR ruby test/gem_install_feature_test.rb   # assets built already (DIR/toolchain.json)
#
# Needs the local Spinel checkout built with Fluxpinel (SPINEL, or
# ~/spinel-src-dl/spinel); only read. Skips without it.
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"
require "net/http"
require "socket"
require "timeout"
require "json"
require "rbconfig"

ROOT = File.expand_path("..", __dir__)
VERSION = File.read(File.join(ROOT, "lib/rusp.rb"))[/^\s*VERSION = "([^"]+)"/, 1]
PINNED = File.read(File.join(ROOT, "SPINEL_VERSION")).lines.first.strip
LOCAL_SPINEL = [ENV["SPINEL"].to_s, File.expand_path("~/spinel-src-dl/spinel/spinel")].find { |f| !f.empty? && File.executable?(f) }
REPO = LOCAL_SPINEL ? File.dirname(LOCAL_SPINEL) : ""
GEM_LIMIT = 100 * 1024

module GemInstall
  WORK = Dir.mktmpdir("rusp-gem")
  GEM_HOME = File.join(WORK, "gems")
  APP = File.join(WORK, "blog")
  SYSTEM_PATH = "/usr/bin:/bin:/usr/sbin:/sbin"

  def self.assets = @assets
  def self.gem_file = @gem
  def self.gem_dir = File.join(GEM_HOME, "gems", "rusp-#{VERSION}")
  def self.home(n = "") = File.join(WORK, "home#{n}")
  def self.cache(n = "") = File.join(home(n), ".cache", "rusp", VERSION)
  def self.spinels(n = "") = File.join(home(n), ".cache", "rusp", "spinel")

  def self.path
    stub = File.join(GEM_HOME, "bin", "rusp")
    ruby_dir = File.exist?(stub) && File.open(stub, &:gets).to_s.include?("env") ? ":#{RbConfig::CONFIG["bindir"]}" : ""
    "#{File.join(GEM_HOME, "bin")}:#{SYSTEM_PATH}#{ruby_dir}"
  end

  def self.env(n: "", url: assets, extra: {})
    { "HOME" => home(n), "GEM_HOME" => GEM_HOME, "GEM_PATH" => GEM_HOME, "PATH" => path, "SPINEL" => nil,
      "RUSP_TOOLCHAIN_URL" => "file://#{url}", "RUSP_SPINEL_REPO" => REPO, "RUSP_CACHE_DIR" => nil,
      "RUSP_SPINEL_CACHE" => nil, "XDG_CACHE_HOME" => nil, "RUSP_SKIP_SPINEL_CHECK" => nil,
      "BUNDLE_GEMFILE" => nil, "RUBYOPT" => nil, "RUBYLIB" => nil }.merge(extra)
  end

  def self.rusp(*args, dir: WORK, n: "", url: assets, extra: {})
    FileUtils.mkdir_p(home(n))
    out, st = Open3.capture2e(env(n: n, url: url, extra: extra), "rusp", *args, chdir: dir)
    [out.lines.reject { |l| l.include?("warning: inline RBS") }.join, st]
  end

  def self.setup
    @assets = ENV["RUSP_TEST_ASSETS"].to_s.empty? ? File.join(WORK, "assets") : File.expand_path(ENV["RUSP_TEST_ASSETS"])
    unless File.exist?(File.join(@assets, "toolchain.json"))
      out, st = Open3.capture2e({ "RUSP_RELEASE_UNCHECKED" => "1" }, "ruby", File.join(ROOT, "script/release_toolchain.rb"), "--spinel", REPO, "--out", @assets,
                                "--toolchain", File.join(@assets, "toolchain.json"), "--base-url", "https://example.invalid/rusp", chdir: ROOT)
      raise "release_toolchain failed:\n#{out}" unless st.success?
    end
    @gem = File.join(WORK, "rusp-#{VERSION}.gem")
    out, st = Open3.capture2e("gem", "build", "rusp.gemspec", "--output", @gem, chdir: ROOT)
    raise "gem build failed:\n#{out}" unless st.success?
    out, st = Open3.capture2e({ "GEM_HOME" => GEM_HOME, "GEM_PATH" => GEM_HOME },
                              "gem", "install", "--local", "--no-document", "--install-dir", GEM_HOME, @gem)
    raise "gem install failed:\n#{out}" unless st.success?
    # the gem as released with these assets: their toolchain.json is the one it ships
    FileUtils.cp(File.join(@assets, "toolchain.json"), File.join(gem_dir, "installer/toolchain.json"))
    system("chmod", "-R", "a-w", gem_dir)
  end

  def self.cleanup
    system("chmod", "-R", "u+w", WORK)
    FileUtils.rm_rf(WORK)
  end
end

READY = LOCAL_SPINEL && (File.executable?(File.join(REPO, "bin/fluxpinel")) || File.executable?(File.join(REPO, "fluxpinel/build/fluxpinel"))) && system("gem", "--version", out: File::NULL, err: File::NULL)
if READY
  GemInstall.setup
  Minitest.after_run { GemInstall.cleanup }
end

class GemInstallTest < Minitest::Test
  i_suck_and_my_tests_are_order_dependent!

  def setup
    skip "needs the local Spinel checkout built with Fluxpinel (SPINEL=/path/to/spinel) and gem" unless READY
  end

  def rusp(*args, **kw) = GemInstall.rusp(*args, **kw)

  def free_port(range)
    range.find do |p|
      TCPServer.new("127.0.0.1", p).close
      true
    rescue SystemCallError
      false
    end
  end

  def test_a_the_gem_is_the_launcher_only
    size = File.size(GemInstall.gem_file)
    assert_operator size, :<, GEM_LIMIT, "the gem is #{size} bytes"
    files = IO.popen(["tar", "-xOf", GemInstall.gem_file, "data.tar.gz"]) { |io| IO.popen(%w[tar -tzf -], in: io, &:read) }.split("\n").sort
    assert_equal %w[LICENSE README.md exe/rusp installer/rusp_installer.rb installer/toolchain.json], files
    spec = IO.popen(["tar", "-xOf", GemInstall.gem_file, "metadata.gz"]) { |io| IO.popen(%w[gunzip -c], in: io, &:read) }
    assert_match(/^  version: #{Regexp.escape(VERSION)}$/, spec)
    assert_match(/rubygems_mfa_required: 'true'|rubygems_mfa_required: "true"/, spec)
    tc = JSON.parse(File.read(File.join(GemInstall.assets, "toolchain.json")))
    plat = tc.dig("assets", "cli").keys.first
    refute_nil plat
    assert tc.dig("assets", "spinel", PINNED, plat), "a Spinel asset for #{plat}"
    puts "\n  gem: #{size} bytes; assets: " +
         Dir.glob(File.join(GemInstall.assets, "*.tar.gz")).map { |f| "#{File.basename(f)} #{(File.size(f) / 1048576.0).round(1)} MB" }.join(", ")
  end

  def test_b_before_the_fix
    out, st = rusp("--version")
    assert st.success?, out
    assert_equal "Rusp #{VERSION} (verified with Spinel #{PINNED[0, 12]})", out.strip
    out, st = rusp("help")
    assert st.success?, out
    assert_match "rusp check --fix", out
    out, st = rusp("check")
    refute st.success?
    assert_match(/(?:✗|FAIL) framework: Rusp #{Regexp.escape(VERSION)} is not installed yet/, out)
    out, st = rusp("new", "early")
    refute st.success?
    assert_match "rusp check --fix", out
  end

  def test_c_check_fix_installs_the_assets
    out, st = rusp("check", "--fix")
    assert st.success?, out
    assert_match(/^  downloading framework #{Regexp.escape(VERSION)} \([\d.]+ (MB|KB)\)$/, out)
    assert_match(/framework #{Regexp.escape(VERSION)}: downloaded, sha256 verified, installed in .* \([\d.]+ (MB|KB) in [\d.]+s\)/, out)
    assert_match(/Rusp #{Regexp.escape(VERSION)} is set up: [\d.]+ MB downloaded and verified in [\d.]+s/, out)
    assert_match(/Spinel #{PINNED[0, 12]} with Fluxpinel: downloaded, sha256 verified/, out)
    assert_match "rusp command #{VERSION}: downloaded, sha256 verified (no compile)", out
    assert_match "SQLite: downloaded, sha256 verified (no compile)", out
    refute_match "compiling SQLite", out
    refute_match "compiling the rusp command", out
    assert_match "Everything Rusp needs is here", out
    assert File.exist?(File.join(GemInstall.cache, "framework/lib/rusp.rb"))
    assert File.executable?(File.join(GemInstall.cache, "cli/rusp"))
    assert File.executable?(File.join(GemInstall.spinels, PINNED, "bin/fluxpinel"))
    out, st = rusp("check", "--fix") # again: only reports
    assert st.success?, out
    assert_match "framework #{VERSION}: installed already", out
  end

  def test_d_new_build_serve_and_server
    out, st = rusp("new", "blog")
    assert st.success?, out
    assert_equal PINNED, File.read(File.join(GemInstall::APP, "rusp.lock"))[/^spinel (\h+)$/, 1]
    out, st = rusp("generate", "scaffold", "Post", "title:string", dir: GemInstall::APP)
    assert st.success?, out
    sqlite = Dir.glob(File.join(GemInstall.cache, "sqlite/**/librusp_sqlite3.{a,dylib,so}")).sort
    assert_equal 3, sqlite.size, "the archive, the nofts archive and the shared library: #{sqlite}"
    stamps = sqlite.map { |f| [f, File.mtime(f)] }
    t0 = Time.now
    out, st = rusp("build", dir: GemInstall::APP)
    assert st.success?, out
    refute_match "compiling SQLite", out
    puts "\n  first rusp build: #{(Time.now - t0).round(1)}s, no SQLite compiled"
    bin = File.join(GemInstall::APP, "bin/blog")
    assert File.executable?(bin), out
    port = free_port(10240..10244)
    log = File.join(GemInstall::WORK, "app.log")
    pid = Process.spawn({ "PORT" => port.to_s, "RUSP_WORKERS" => "1", "RUSP_ENV" => "production", "SECRET_KEY_BASE" => "x" * 64,
                          "DATABASE_PATH" => File.join(GemInstall::WORK, "blog.sqlite3") }, [bin, bin], out: log, err: log, chdir: GemInstall::APP)
    begin
      Timeout.timeout(60) do
        TCPSocket.new("127.0.0.1", port).close
      rescue Errno::ECONNREFUSED
        sleep 0.2
        retry
      end
      # no root route: a plain 404 in production (the welcome page is development's)
      root = Net::HTTP.get_response("127.0.0.1", "/", port)
      assert_equal "404", root.code, File.read(log)
      refute_match "rusp-welcome", root.body
      posts = Net::HTTP.get_response("127.0.0.1", "/posts", port)
      assert_equal "200", posts.code, File.read(log)
      assert_match(/Posts/, posts.body)
    ensure
      Process.kill("TERM", pid)
      Process.wait(pid)
    end
    port = free_port(10245..10249)
    log = File.join(GemInstall::WORK, "server.log")
    pid = Process.spawn(GemInstall.env(extra: { "PORT" => port.to_s }), "rusp", "server", chdir: GemInstall::APP, out: log, err: log, pgroup: true)
    begin
      code = ""
      Timeout.timeout(900) do
        until code == "200"
          sleep 1
          code = begin
            Net::HTTP.get_response("127.0.0.1", "/posts", port).code
          rescue SystemCallError, EOFError, Net::ReadTimeout
            ""
          end
        end
      end
      assert_equal "200", code, File.read(log)
      assert_match "id=\"rusp-welcome\"", Net::HTTP.get_response("127.0.0.1", "/", port).body, "the welcome page in development"
      refute_match "compiling SQLite", File.read(log)
      assert_equal stamps, sqlite.map { |f| [f, File.mtime(f)] }, "the prebuilt SQLite was used as it is"
    ensure
      begin
        Process.kill("TERM", -pid)
        sleep 1
        Process.kill("KILL", -pid)
      rescue Errno::ESRCH, Errno::EPERM # the group is gone (macOS answers EPERM when only a zombie is left)
        nil
      end
      Process.wait(pid)
    end
  end

  def test_e_a_tampered_asset_is_refused
    tampered = File.join(GemInstall::WORK, "tampered")
    FileUtils.mkdir_p(tampered)
    Dir.glob(File.join(GemInstall.assets, "*")).each { |f| FileUtils.cp(f, tampered) }
    cli = Dir.glob(File.join(tampered, "rusp-cli-*.tar.gz")).first
    File.open(cli, "ab") { |f| f.write("x") }
    out, st = rusp("check", "--fix", n: "2", url: tampered)
    assert st.success?, out
    assert_match(/rusp-cli-#{Regexp.escape(VERSION)}-[\w-]+\.tar\.gz: \d+ bytes, but the gem's toolchain\.json says \d+/, out)
    assert_match "compiling it from the framework with Spinel", out
    refute File.exist?(File.join(GemInstall.cache("2"), "cli/rusp")), "the refused asset is not installed"
    # a tampered framework has no fallback
    fw = Dir.glob(File.join(tampered, "rusp-framework-*.tar.gz")).first
    bytes = File.binread(fw)
    bytes.setbyte(bytes.size / 2, bytes.getbyte(bytes.size / 2) ^ 1)
    File.binwrite(fw, bytes)
    out, st = rusp("check", "--fix", n: "3", url: tampered)
    refute st.success?
    assert_match(/sha256 \h+ does not match the gem's toolchain\.json/, out)
    assert_match "The file is not the one this gem expects", out
    refute File.exist?(File.join(GemInstall.cache("3"), "framework")), "nothing half installed"
  end

  def test_f_a_platform_with_no_assets_builds_instead
    bare = File.join(GemInstall::WORK, "bare")
    FileUtils.mkdir_p(bare)
    FileUtils.cp(Dir.glob(File.join(GemInstall.assets, "rusp-framework-*.tar.gz")), bare)
    # the gem's toolchain.json lists no command and no Spinel for this platform
    json = File.join(GemInstall.gem_dir, "installer/toolchain.json")
    saved = File.read(json)
    tc = JSON.parse(saved)
    tc["assets"]["cli"] = {}
    tc["assets"]["spinel"] = {}
    tc["assets"]["sqlite"] = {}
    system("chmod", "u+w", File.dirname(json), json)
    File.write(json, JSON.generate(tc))
    unless ENV["RUSP_TEST_FULL"] == "1"
      FileUtils.mkdir_p(GemInstall.spinels("4"))
      system("cp", "-Rc", File.join(GemInstall.spinels, PINNED), GemInstall.spinels("4")) ||
        system("cp", "-R", File.join(GemInstall.spinels, PINNED), GemInstall.spinels("4"))
    end
    begin
      out, st = rusp("check", "--fix", n: "4", url: bare)
      assert st.success?, out
      assert_match "no prebuilt rusp command for", out
      assert_match "compiling it from the framework with Spinel", out
      assert_match "no prebuilt SQLite for", out
      assert_match "SQLite: compiled into", out # by the command's own check --fix
      if ENV["RUSP_TEST_FULL"] == "1"
        assert_match "Building Spinel #{PINNED[0, 12]} from source", out
        assert_match(/Building Spinel \(make\) \(\d+s\)/, out)
      else
        assert_match "Spinel #{PINNED[0, 12]}: installed already", out
      end
      assert_match "Everything Rusp needs is here", out
    ensure
      File.write(json, saved)
    end
  end
end
