# `rusp upgrade`, offline, between two locally built versions: this
# checkout's gem (its toolchain.json signed with a scratch Ed25519 key, which
# the installed gem then trusts) and a next patch version made from it (its
# lib/rusp.rb VERSION and a CHANGELOG entry changed; the same Spinel and
# SQLite), each published as a release directory (its gem, assets and signed
# toolchain-<version>.json) that RUSP_TOOLCHAIN_URL=file://.../{version}
# points at. From 0.1.0.alpha4 on a version's command and framework are its
# gem, which `rusp upgrade` installs. Then:
#
#   - --dry-run says what would change (installing the next gem among it)
#     and changes nothing;
#   - a toolchain-<version>.json that does not match its signature is refused;
#   - the upgrade installs the next version's gem, moves rusp.lock and the
#     Gemfile's rusp line, shows the CHANGELOG with its breaking change,
#     and runs rusp check --fix on it;
#   - `rusp upgrade` back is a rollback with no download or install at all.
#
#   ruby test/upgrade_feature_test.rb
#   RUSP_TEST_ASSETS=DIR ...   assets of this version built already (unsigned is fine: they are re-signed)
#
# Needs the local Spinel checkout built with Fluxpinel at the pin (to build
# the assets) unless RUSP_TEST_ASSETS is given; skips without either.
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"
require_relative "support/spinel_shim"
require "json"
require "openssl"
require "digest"
require "zlib"
require "rubygems/package"
require "rbconfig"

ROOT = File.expand_path("..", __dir__)
V1 = File.read(File.join(ROOT, "lib/rusp.rb"))[/^\s*VERSION = "([^"]+)"/, 1]
V2 = V1.sub(/(\d+)\z/) { (Regexp.last_match(1).to_i + 1).to_s }
PINNED = File.read(File.join(ROOT, "SPINEL_VERSION")).lines.first.strip
LOCAL_SPINEL = [ENV["SPINEL"].to_s, File.expand_path("~/spinel-src-dl/spinel/spinel")].find { |f| !f.empty? && File.executable?(f) }
REPO = LOCAL_SPINEL ? SpinelShim.real_dir(File.dirname(LOCAL_SPINEL)) : "" # (packed as a release: the real directory, not script/test's shim of links)

module Up
  WORK = Dir.mktmpdir("rusp-upgrade")
  GEM_HOME = File.join(WORK, "gems")
  HOME = File.join(WORK, "home")
  REL = File.join(WORK, "releases")
  APP = File.join(WORK, "shop")
  KEY = OpenSSL::PKey.generate_key("ED25519")

  def self.gem_dir = File.join(GEM_HOME, "gems", "rusp-#{V1}")
  def self.cache(v) = File.join(HOME, ".cache", "rusp", v)

  def self.env(url)
    stub = File.join(GEM_HOME, "bin", "rusp")
    ruby_dir = File.exist?(stub) && File.open(stub, &:gets).to_s.include?("env") ? ":#{RbConfig::CONFIG["bindir"]}" : ""
    { "HOME" => HOME, "GEM_HOME" => GEM_HOME, "GEM_PATH" => GEM_HOME, "PATH" => "#{GEM_HOME}/bin:/usr/bin:/bin:/usr/sbin:/sbin#{ruby_dir}",
      "SPINEL" => nil, "RUSP_TOOLCHAIN_URL" => "file://#{url}/{version}", "RUSP_CACHE_DIR" => nil, "RUSP_SPINEL_CACHE" => nil,
      "XDG_CACHE_HOME" => nil, "RUBYOPT" => nil, "RUBYLIB" => nil, "RUSP_GEM_PATH" => nil, "RUSP_NESTED" => nil }
  end

  def self.rusp(*args, dir: APP, url: REL)
    out, st = Open3.capture2e(env(url), "rusp", *args, chdir: dir)
    [out.lines.reject { |l| l.include?("warning: inline RBS") }.join, st]
  end

  def self.record(path, base)
    { "name" => File.basename(path), "size" => File.size(path), "sha256" => Digest::SHA256.file(path).hexdigest,
      "url" => "https://example.invalid/#{base}/#{File.basename(path)}" }
  end

  # Writes dir/toolchain.json and the signed toolchain-<v>.json(.sig).
  def self.publish(dir, tc)
    tc["signing_keys"] = [KEY.public_to_pem]
    json = JSON.pretty_generate(tc) + "\n"
    File.write(File.join(dir, "toolchain.json"), json)
    File.write(File.join(dir, "toolchain-#{tc["version"]}.json"), json)
    File.write(File.join(dir, "toolchain-#{tc["version"]}.json.sig"), [KEY.sign(nil, json)].pack("m0"))
  end

  # The gem of version v built from this checkout (a copy, with lib/rusp.rb's
  # VERSION and the CHANGELOG changed for the next version).
  def self.build_gem(v, out, tc = nil)
    Dir.mktmpdir("rusp-next") do |d|
      src = File.join(d, "src")
      FileUtils.cp_r(ROOT, src, preserve: true) unless v == V1
      root = v == V1 ? ROOT : src
      if v != V1
        rb = File.join(root, "lib/rusp.rb")
        File.write(rb, File.read(rb).sub(/^(\s*VERSION = ")[^"]+"/) { "#{Regexp.last_match(1)}#{v}\"" })
        log = File.join(root, "CHANGELOG.md")
        File.write(log, File.read(log).sub("# Changelog\n", "# Changelog\n\n## #{v}\n\n- Breaking: `Rusp.example` is renamed `Rusp.sample`.\n- Faster builds.\n"))
      end
      File.write(File.join(root, "installer/toolchain.json"), JSON.pretty_generate(tc)) if tc # (as script/release_gem.rb ships it)
      o, st = Open3.capture2e("gem", "build", "rusp.gemspec", "--output", out, chdir: root)
      raise "gem build #{v} failed:\n#{o}" unless st.success?
    end
  end

  def self.setup
    v1 = File.join(REL, V1)
    v2 = File.join(REL, V2)
    FileUtils.mkdir_p([v1, v2, HOME])
    built = ENV["RUSP_TEST_ASSETS"].to_s.empty? ? File.join(WORK, "built") : File.expand_path(ENV["RUSP_TEST_ASSETS"])
    unless File.exist?(File.join(built, "toolchain.json"))
      [["--spinel", REPO], ["--sqlite-source"]].each do |extra|
        out, st = Open3.capture2e({ "RUSP_RELEASE_UNCHECKED" => "1" }, "ruby", File.join(ROOT, "script/release_toolchain.rb"), *extra, "--out", built,
                                  "--toolchain", File.join(built, "toolchain.json"), chdir: ROOT)
        raise "release_toolchain failed:\n#{out}" unless st.success?
      end
    end
    tc1 = JSON.parse(File.read(File.join(built, "toolchain.json")))
    tc1["version"] = V1
    Dir.glob(File.join(built, "*.tar.gz")).each { |f| [v1, v2].each { |d| FileUtils.cp(f, d) } }
    publish(v1, tc1)
    tc2 = JSON.parse(JSON.generate(tc1))
    tc2["version"] = V2
    tc2["changelog"] = "## #{V2}\n\n- Breaking: `Rusp.example` is renamed `Rusp.sample`.\n- Faster builds."
    publish(v2, tc2)
    gem1 = File.join(v1, "rusp-#{V1}.gem")
    build_gem(V1, gem1)
    build_gem(V2, File.join(v2, "rusp-#{V2}.gem"), JSON.parse(File.read(File.join(v2, "toolchain.json"))))
    out, st = Open3.capture2e({ "GEM_HOME" => GEM_HOME, "GEM_PATH" => GEM_HOME },
                              "gem", "install", "--local", "--no-document", "--install-dir", GEM_HOME, gem1)
    raise "gem install failed:\n#{out}" unless st.success?
    FileUtils.cp(File.join(v1, "toolchain.json"), File.join(gem_dir, "installer/toolchain.json")) # released with these keys
  end
end

READY = (!ENV["RUSP_TEST_ASSETS"].to_s.empty? || (LOCAL_SPINEL && (File.executable?(File.join(REPO, "bin/fluxpinel")) || File.executable?(File.join(REPO, "fluxpinel/build/fluxpinel"))))) &&
        system("gem", "--version", out: File::NULL, err: File::NULL)
if READY
  Up.setup
  Minitest.after_run { FileUtils.rm_rf(Up::WORK) }
end

class UpgradeTest < Minitest::Test
  i_suck_and_my_tests_are_order_dependent!

  def setup
    skip "needs the local Spinel checkout built with Fluxpinel and gem" unless READY
    return if File.exist?(File.join(Up::APP, "rusp.lock"))
    out, st = Up.rusp("check", "--fix", dir: Up::WORK)
    raise "check --fix failed:\n#{out}" unless st.success?
    out, st = Up.rusp("new", "shop", dir: Up::WORK)
    raise "new failed:\n#{out}" unless st.success?
    File.write(File.join(Up::APP, "Gemfile"), File.read(File.join(Up::APP, "Gemfile")) + "gem \"rusp\", \"#{V1}\"\n")
    # (as after rusp new: what the app needs at this version, its language server
    # included, so going back to it later downloads nothing)
    out, st = Up.rusp("check", "--fix")
    raise "check --fix in the app failed:\n#{out}" unless st.success?
  end

  def lock = File.read(File.join(Up::APP, "rusp.lock"))

  def test_a_dry_run_changes_nothing
    before = lock
    out, st = Up.rusp("upgrade", V2, "--dry-run")
    assert st.success?, out
    assert_match "Rusp #{V1} -> #{V2} (dry run: nothing is changed)", out
    assert_match "signed release file, verified", out
    assert_match "needs           the rusp #{V2} gem, not installed: gem install rusp -v #{V2}", out
    assert_match "would change  rusp.lock", out
    assert_match "- rusp #{V1}", out
    assert_match "+ rusp #{V2}", out
    assert_match "+ gem \"rusp\", \"#{V2}\"", out
    assert_match "Breaking: `Rusp.example` is renamed", out
    assert_equal before, lock
    refute File.exist?(File.join(Up::GEM_HOME, "gems", "rusp-#{V2}")), "nothing installed"
  end

  def test_b_a_tampered_toolchain_is_refused
    bad = File.join(Up::WORK, "bad-toolchain")
    FileUtils.cp_r(Up::REL, bad)
    f = File.join(bad, V2, "toolchain-#{V2}.json")
    File.write(f, File.read(f).sub(/"sha256": "\h/, "\"sha256\": \"0"))
    out, st = Up.rusp("upgrade", V2, "--dry-run", url: bad)
    refute st.success?
    assert_match "its signature does not verify with the keys this Rusp trusts; refusing it", out
  end

  def test_d_the_upgrade
    # rusp upgrade installs no gem: without it, it stops and says how
    out, st = Up.rusp("upgrade", V2)
    refute st.success?, out
    assert_match "rusp #{V2} is not installed: its command and framework come with its gem.", out
    assert_match "gem install rusp -v #{V2}, or bundle install", out
    refute_match "Installing", out
    refute File.directory?(File.join(Up::GEM_HOME, "gems", "rusp-#{V2}")), "nothing installed"
    refute_match(/^rusp #{Regexp.escape(V2)}$/, lock)
    o, s2 = Open3.capture2e({ "GEM_HOME" => Up::GEM_HOME, "GEM_PATH" => Up::GEM_HOME },
                            "gem", "install", "--local", "--no-document", "--install-dir", Up::GEM_HOME, File.join(Up::REL, V2, "rusp-#{V2}.gem"))
    assert s2.success?, o
    out, st = Up.rusp("upgrade", V2)
    assert st.success?, out
    refute_match "Installing", out
    assert File.directory?(File.join(Up::GEM_HOME, "gems", "rusp-#{V2}"))
    assert_match(/^rusp #{Regexp.escape(V2)}$/, lock)
    assert_match "gem \"rusp\", \"#{V2}\"", File.read(File.join(Up::APP, "Gemfile"))
    assert_match "Breaking changes:", out
    assert_match "No problems found", out
    assert_match "Commit rusp.lock and the Gemfile.", out
    out, = Up.rusp("--version")
    assert_match "Rusp #{V2}", out # the app's version is the one in use here
  end

  def test_e_rollback_downloads_nothing
    empty = File.join(Up::WORK, "offline")
    FileUtils.mkdir_p(empty)
    out, st = Up.rusp("upgrade", V1, url: empty)
    assert st.success?, out
    refute_match(/Downloading|Installing/, out)
    assert_match(/^rusp #{Regexp.escape(V1)}$/, lock)
    assert_match "Going back to #{V1} undoes:", out
  end
end
