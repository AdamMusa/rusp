# `rusp upgrade`, offline, between two locally built versions: this
# checkout's (signed with a scratch Ed25519 key, which the installed gem's
# toolchain.json then trusts) and a next patch version made from it (its
# framework with the version and a CHANGELOG entry changed; the same
# command and Spinel), published side by side as release directories that
# RUSP_TOOLCHAIN_URL=file://.../{version} points at. Then:
#
#   - --dry-run says what would change and changes nothing;
#   - a toolchain-<version>.json that does not match its signature is refused;
#   - an asset that does not match the signed toolchain is refused;
#   - the upgrade installs the next version, moves rusp.lock and the
#     Gemfile's rusp line, shows the CHANGELOG with its breaking change,
#     and runs rusp check;
#   - `rusp upgrade` back is a rollback with no download at all.
#
#   ruby test/upgrade_feature_test.rb
#   RUSP_TEST_ASSETS=DIR ...   assets of this version built already (unsigned is fine: they are re-signed)
#
# Needs the local Spinel checkout built with Fluxpinel; skips without it.
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"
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
REPO = LOCAL_SPINEL ? File.dirname(LOCAL_SPINEL) : ""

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
      "XDG_CACHE_HOME" => nil, "RUBYOPT" => nil, "RUBYLIB" => nil }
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

  # The next version's framework: this one's, with lib/rusp.rb's VERSION and
  # a CHANGELOG entry changed.
  def self.next_framework(src, out)
    entries = []
    Zlib::GzipReader.open(src) do |gz|
      Gem::Package::TarReader.new(gz).each do |e|
        data = e.file? ? e.read.to_s : nil
        if e.full_name == "lib/rusp.rb"
          data = data.sub(/^(\s*VERSION = ")[^"]+"/) { "#{Regexp.last_match(1)}#{V2}\"" }
        elsif e.full_name == "CHANGELOG.md"
          data = data.sub("# Changelog\n", "# Changelog\n\n## #{V2}\n\n- Breaking: `Rusp.example` is renamed `Rusp.sample`.\n- Faster builds.\n")
        end
        entries << [e.full_name, e.header.mode, data, e.symlink? ? e.header.linkname : nil]
      end
    end
    File.open(out, "wb") do |f|
      gz = Zlib::GzipWriter.new(f)
      Gem::Package::TarWriter.new(gz) do |tar|
        entries.each do |name, mode, data, link|
          if link
            tar.add_symlink(name, link, 0o777)
          elsif data
            tar.add_file_simple(name, mode & 0o755, data.bytesize) { |io| io.write(data) }
          end
        end
      end
      gz.close
    end
  end

  def self.setup
    v1 = File.join(REL, V1)
    v2 = File.join(REL, V2)
    FileUtils.mkdir_p([v1, v2, HOME])
    built = ENV["RUSP_TEST_ASSETS"].to_s.empty? ? File.join(WORK, "built") : File.expand_path(ENV["RUSP_TEST_ASSETS"])
    unless File.exist?(File.join(built, "toolchain.json"))
      out, st = Open3.capture2e({ "RUSP_RELEASE_UNCHECKED" => "1" }, "ruby", File.join(ROOT, "script/release_toolchain.rb"), "--spinel", REPO, "--out", built,
                                "--toolchain", File.join(built, "toolchain.json"), chdir: ROOT)
      raise "release_toolchain failed:\n#{out}" unless st.success?
    end
    tc1 = JSON.parse(File.read(File.join(built, "toolchain.json")))
    Dir.glob(File.join(built, "*.tar.gz")).each { |f| FileUtils.cp(f, v1) }
    publish(v1, tc1)
    # the next version: a new framework, the same command (renamed) and Spinel
    next_framework(File.join(v1, "rusp-framework-#{V1}.tar.gz"), File.join(v2, "rusp-framework-#{V2}.tar.gz"))
    tc2 = JSON.parse(JSON.generate(tc1))
    tc2["version"] = V2
    tc2["changelog"] = "## #{V2}\n\n- Breaking: `Rusp.example` is renamed `Rusp.sample`.\n- Faster builds."
    tc2["assets"]["framework"] = record(File.join(v2, "rusp-framework-#{V2}.tar.gz"), V2)
    tc2["assets"]["cli"].each do |plat, rec|
      name = rec["name"].sub(V1, V2)
      FileUtils.cp(File.join(v1, rec["name"]), File.join(v2, name))
      tc2["assets"]["cli"][plat] = record(File.join(v2, name), V2)
    end
    Dir.glob(File.join(v1, "{spinel,sqlite}-*.tar.gz")).each { |f| FileUtils.cp(f, v2) } # (same vendor/sqlite: same key)
    publish(v2, tc2)
    gem = File.join(WORK, "rusp.gem")
    out, st = Open3.capture2e("gem", "build", "rusp.gemspec", "--output", gem, chdir: ROOT)
    raise "gem build failed:\n#{out}" unless st.success?
    out, st = Open3.capture2e({ "GEM_HOME" => GEM_HOME, "GEM_PATH" => GEM_HOME },
                              "gem", "install", "--local", "--no-document", "--install-dir", GEM_HOME, gem)
    raise "gem install failed:\n#{out}" unless st.success?
    FileUtils.cp(File.join(v1, "toolchain.json"), File.join(gem_dir, "installer/toolchain.json")) # released with these keys
  end
end

READY = LOCAL_SPINEL && (File.executable?(File.join(REPO, "bin/fluxpinel")) || File.executable?(File.join(REPO, "fluxpinel/build/fluxpinel"))) && system("gem", "--version", out: File::NULL, err: File::NULL)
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
  end

  def lock = File.read(File.join(Up::APP, "rusp.lock"))

  def test_a_dry_run_changes_nothing
    before = lock
    out, st = Up.rusp("upgrade", V2, "--dry-run")
    assert st.success?, out
    assert_match "Rusp #{V1} -> #{V2} (dry run: nothing is changed)", out
    assert_match "signed release file, verified", out
    assert_match "would download  rusp-framework-#{V2}.tar.gz", out
    assert_match "would change  rusp.lock", out
    assert_match "- rusp #{V1}", out
    assert_match "+ rusp #{V2}", out
    assert_match "+ gem \"rusp\", \"#{V2}\"", out
    assert_match "Breaking: `Rusp.example` is renamed", out
    assert_equal before, lock
    refute File.exist?(Up.cache(V2))
  end

  def test_b_a_tampered_toolchain_is_refused
    bad = File.join(Up::WORK, "bad-toolchain")
    FileUtils.cp_r(Up::REL, bad)
    f = File.join(bad, V2, "toolchain-#{V2}.json")
    File.write(f, File.read(f).sub(/"sha256": "\h/, "\"sha256\": \"0"))
    out, st = Up.rusp("upgrade", V2, url: bad)
    refute st.success?
    assert_match "its signature does not verify with the keys this Rusp trusts; refusing it", out
    refute File.exist?(Up.cache(V2))
  end

  def test_c_a_tampered_asset_is_refused
    bad = File.join(Up::WORK, "bad-asset")
    FileUtils.cp_r(Up::REL, bad)
    fw = File.join(bad, V2, "rusp-framework-#{V2}.tar.gz")
    bytes = File.binread(fw)
    bytes.setbyte(100, bytes.getbyte(100) ^ 1)
    File.binwrite(fw, bytes)
    before = lock
    out, st = Up.rusp("upgrade", V2, url: bad)
    refute st.success?
    assert_match(/rusp-framework-#{Regexp.escape(V2)}\.tar\.gz: sha256 \h+ does not match/, out)
    assert_equal before, lock
    refute File.exist?(File.join(Up.cache(V2), "framework"))
  end

  def test_d_the_upgrade
    out, st = Up.rusp("upgrade", V2)
    assert st.success?, out
    assert_match "framework #{V2}: downloaded, sha256 verified", out
    assert_match "rusp command #{V2}: downloaded, sha256 verified", out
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
    assert_match "framework #{V1}: installed already", out
    assert_match "rusp command #{V1}: installed already", out
    refute_match "downloaded", out
    assert_match(/^rusp #{Regexp.escape(V1)}$/, lock)
    assert_match "Going back to #{V1} undoes:", out
  end
end
