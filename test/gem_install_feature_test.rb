# The rusp gem end to end, without publishing anything: builds
# rusp.gemspec, installs the .gem into a scratch GEM_HOME and, with a PATH
# of only that bin/ and the system tools (SPINEL set, a scratch HOME for the
# per-user cache), runs `rusp --version`, `rusp new blog`, a scaffold and
# `rusp build`; starts the binary on a port in 9960-9969 and fetches / and
# /posts; then `rusp doctor` with SPINEL unset. The installed gem is made
# read-only first, so anything written inside it fails the run.
# Skips when Spinel is not installed.
#
#   SPINEL=/path/to/spinel ruby test/gem_install_feature_test.rb
#   RUSP_GEM=pkg/rusp-0.1.0.gem ruby test/gem_install_feature_test.rb   # a gem built already
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"
require "net/http"
require "socket"
require "timeout"
require "rbconfig"

ROOT = File.expand_path("..", __dir__)
VERSION = File.read(File.join(ROOT, "lib/rusp.rb"))[/^\s*VERSION = "([^"]+)"/, 1]
PINNED = File.read(File.join(ROOT, "SPINEL_VERSION")).strip
SPINEL_BIN = [ENV["SPINEL"].to_s, File.expand_path("~/spinel-src-dl/spinel/spinel"),
              *ENV["PATH"].to_s.split(File::PATH_SEPARATOR).map { |d| File.join(d, "spinel") }]
             .find { |f| !f.empty? && File.file?(f) && File.executable?(f) }

module GemInstall
  WORK = Dir.mktmpdir("rusp-gem")
  GEM_HOME = File.join(WORK, "gems")
  HOME = File.join(WORK, "home")
  APP = File.join(WORK, "blog")
  SYSTEM_PATH = "/usr/bin:/bin:/usr/sbin:/sbin"

  def self.gem_dir = File.join(GEM_HOME, "gems", "rusp-#{VERSION}")
  def self.cache = File.join(HOME, ".cache", "rusp", VERSION)

  def self.path
    stub = File.join(GEM_HOME, "bin", "rusp")
    # A binstub that starts with `#!/usr/bin/env ruby` needs ruby on PATH.
    ruby_dir = File.exist?(stub) && File.open(stub, &:gets).to_s.include?("env") ? ":#{RbConfig::CONFIG["bindir"]}" : ""
    "#{File.join(GEM_HOME, "bin")}:#{SYSTEM_PATH}#{ruby_dir}"
  end

  def self.env(spinel: true)
    e = { "HOME" => HOME, "GEM_HOME" => GEM_HOME, "GEM_PATH" => GEM_HOME, "PATH" => path,
          "SPINEL" => spinel ? SPINEL_BIN : nil, "RUSP_CACHE_DIR" => nil, "XDG_CACHE_HOME" => nil,
          "BUNDLE_GEMFILE" => nil, "RUBYOPT" => nil, "RUBYLIB" => nil }
    e
  end

  def self.rusp(*args, dir: WORK, spinel: true)
    Open3.capture2e(env(spinel: spinel), "rusp", *args, chdir: dir)
  end

  def self.files_in_gem_dir
    Dir.glob("**/*", File::FNM_DOTMATCH, base: gem_dir).reject { |f| f.end_with?(".") }.sort
  end

  # The gem: RUSP_GEM, or built now from this checkout's committed file list.
  def self.setup
    FileUtils.mkdir_p(HOME)
    gem = ENV["RUSP_GEM"].to_s
    if gem.empty?
      gem = File.join(WORK, "rusp-#{VERSION}.gem")
      out, st = Open3.capture2e("gem", "build", "rusp.gemspec", "--output", gem, chdir: ROOT)
      raise "gem build failed:\n#{out}" unless st.success?
    end
    @gem = File.expand_path(gem)
    out, st = Open3.capture2e({ "GEM_HOME" => GEM_HOME, "GEM_PATH" => GEM_HOME },
                              "gem", "install", "--local", "--no-document", "--install-dir", GEM_HOME, @gem)
    raise "gem install failed:\n#{out}" unless st.success?
    @before = files_in_gem_dir
    system("chmod", "-R", "a-w", gem_dir)
  end

  def self.gem_file = @gem
  def self.before = @before

  def self.cleanup
    system("chmod", "-R", "u+w", WORK)
    FileUtils.rm_rf(WORK)
  end
end

if SPINEL_BIN
  GemInstall.setup
  Minitest.after_run { GemInstall.cleanup }
end

class GemInstallTest < Minitest::Test
  i_suck_and_my_tests_are_order_dependent!

  def setup
    skip "Spinel is not installed (set SPINEL=/path/to/spinel)" unless SPINEL_BIN
  end

  def rusp(*args, **kw)
    out, st = GemInstall.rusp(*args, **kw)
    [out.lines.reject { |l| l.include?("warning: inline RBS") }.join, st]
  end

  def test_a_gem_holds_the_framework_and_the_cli_only
    files = IO.popen(["tar", "-xOf", GemInstall.gem_file, "data.tar.gz"]) { |io| IO.popen(%w[tar -tzf -], in: io, &:read) }.split("\n")
    %w[exe/rusp cli/rusp.rb cli/generators.rb lib/rusp.rb lib/rusp/assets/turbo.min.js
       vendor/sqlite/sqlite3.c vendor/sqlite/build.sh SPINEL_VERSION LICENSE].each { |f| assert_includes files, f }
    stray = files.select { |f| f.match?(%r{\A(test|bench|examples|docs|script|bin|build)/}) || f == "cli/config.rb" }
    assert_empty stray, "files that belong to the repository only"
    tracked = IO.popen(["git", "-C", ROOT, "ls-files"], &:read).split("\n")
    assert_empty files - tracked, "files git does not track" if ENV["RUSP_GEM"].to_s.empty?
    spec = IO.popen(["tar", "-xOf", GemInstall.gem_file, "metadata.gz"]) { |io| IO.popen(%w[gunzip -c], in: io, &:read) }
    assert_match(/^  version: #{Regexp.escape(VERSION)}$/, spec)
    assert_match(/rubygems_mfa_required: 'true'|rubygems_mfa_required: "true"/, spec)
    assert_match "- MIT", spec
    assert_match "source_code_uri: https://github.com/AdamMusa/rusp", spec
    assert_match "changelog_uri:", spec
  end

  def test_b_version
    out, st = rusp("--version")
    assert st.success?, out
    assert_equal "Rusp #{VERSION} (verified with Spinel #{PINNED[0, 12]})", out.strip
  end

  def test_c_new_scaffold_build
    out, st = rusp("new", "blog")
    assert st.success?, out
    assert_match "compiling the rusp command with Spinel", out
    assert File.exist?(File.join(GemInstall::APP, "config/routes.rb")), out
    out, st = rusp("generate", "scaffold", "Post", "title:string", dir: GemInstall::APP)
    assert st.success?, out
    assert File.exist?(File.join(GemInstall::APP, "app/models/post.rb")), out
    out, st = rusp("build", dir: GemInstall::APP)
    assert st.success?, out
    assert File.executable?(File.join(GemInstall::APP, "bin/blog")), out
    # the compiled command and SQLite are in the per-user cache, nothing in the gem
    assert_equal 1, Dir.glob(File.join(GemInstall.cache, "cli-*/rusp")).size
    # with FTS5, or without it (sqlite/nofts) for an app that uses no full-text search
    assert(%w[sqlite/librusp_sqlite3.a sqlite/nofts/librusp_sqlite3.a].any? { |a| File.exist?(File.join(GemInstall.cache, a)) })
    assert_equal GemInstall.before, GemInstall.files_in_gem_dir
  end

  def test_d_the_built_app_serves_pages
    bin = File.join(GemInstall::APP, "bin/blog")
    skip "no bin/blog (test_c failed)" unless File.executable?(bin)
    port = (9960..9969).find do |p|
      TCPServer.new("127.0.0.1", p).close
      true
    rescue SystemCallError
      false
    end
    skip "ports 9960-9969 are all in use" unless port
    log = File.join(GemInstall::WORK, "server.log")
    pid = Process.spawn({ "PORT" => port.to_s, "RUSP_WORKERS" => "1", "RUSP_ENV" => "production",
                          "SECRET_KEY_BASE" => "x" * 64, "DATABASE_PATH" => File.join(GemInstall::WORK, "blog.sqlite3") },
                        [bin, bin], out: log, err: log, chdir: GemInstall::APP)
    begin
      Timeout.timeout(20) do
        TCPSocket.new("127.0.0.1", port).close
      rescue Errno::ECONNREFUSED
        sleep 0.1
        retry
      end
      home = Net::HTTP.get_response("127.0.0.1", "/", port)
      assert_equal "200", home.code, File.read(log)
      posts = Net::HTTP.get_response("127.0.0.1", "/posts", port)
      assert_equal "200", posts.code, File.read(log)
      assert_match(/Posts/, posts.body)
    ensure
      Process.kill("TERM", pid)
      Process.wait(pid)
    end
  end

  def test_e_doctor_without_spinel_prints_the_install_steps
    %w[doctor check].each do |cmd|
      out, st = rusp(cmd, dir: GemInstall::APP, spinel: false)
      refute st.success?, out
      assert_match "FAIL  spinel: not found (SPINEL is not set, no spinel on PATH, none installed by `rusp spinel:install`)", out
      assert_match "fix: rusp check --fix (clones and builds Spinel", out
    end
    out, st = rusp("server", dir: GemInstall::APP, spinel: false)
    refute st.success?
    assert_match "rusp: Spinel not found", out
    assert_match "rusp check --fix", out
    assert_match "git clone https://github.com/matz/spinel ~/spinel", out
    assert_match "cd ~/spinel && git checkout #{PINNED[0, 12]} && make deps && make", out
    assert_match "export SPINEL=~/spinel/spinel", out
  end

  def test_f_doctor_with_spinel_runs_the_compiled_command
    out, = rusp("doctor", dir: GemInstall::APP)
    assert_match "Rusp #{VERSION} at #{File.realpath(GemInstall.gem_dir)}", out
    assert_match "ok    spinel: #{SPINEL_BIN}", out
    assert_match %r{#{Regexp.escape(File.join(GemInstall.cache, "sqlite"))}(/nofts)?/librusp_sqlite3\.a}, out
  end
end
