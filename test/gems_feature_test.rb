# Gems (cli/gems.rb): Gemfile parsing, resolution from vendor/gems (the
# fixture gems of test/fixtures/gems) and the local RubyGems install, the
# compatibility check (`facet gems:check`: refused constructs, C
# extensions with Facet's alternative, missing gems), `facet build`
# stopping on a refused gem, and one real build of a single-file app that
# uses a fixture gem, run without a server (`bin/app routes`).
#
#   ruby test/gems_feature_test.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"

ROOT = File.expand_path("..", __dir__)
FACET = File.join(ROOT, "bin/facet")
FIXTURES = File.join(ROOT, "test/fixtures/gems")
WORK = Dir.mktmpdir("facet-gems")
Minitest.after_run { FileUtils.rm_rf(WORK) }

# The Spinel the CLI was built with (cli/config.rb, written by cli/build.sh).
def spinel_path
  cfg = File.join(ROOT, "cli/config.rb")
  return "" unless File.exist?(cfg)
  File.read(cfg)[/^SPINEL = "([^"]*)"/, 1].to_s
end

class GemsTest < Minitest::Test
  def setup
    skip "bin/facet is not built (SPINEL=... cli/build.sh)" unless File.executable?(FACET)
    out, = Open3.capture2e(FACET, "help", "gems:check")
    skip "bin/facet predates gems:check: rebuild it (cli/build.sh)" unless out.include?("gems:check")
  end

  # A scratch app dir with the named fixture gems copied to vendor/gems.
  def app(name, gemfile, fixtures)
    dir = File.join(WORK, name)
    FileUtils.rm_rf(dir)
    FileUtils.mkdir_p(File.join(dir, "vendor/gems"))
    fixtures.each { |f| FileUtils.cp_r(File.join(FIXTURES, f), File.join(dir, "vendor/gems")) }
    File.write(File.join(dir, "Gemfile"), gemfile)
    dir
  end

  # bin/facet in dir; FACET_GEM_PATH="" keeps the machine's gems out unless asked.
  def facet(dir, *args, rubygems: false, env: {})
    e = { "FACET_SKIP_SPINEL_CHECK" => "1" }.merge(env)
    e["FACET_GEM_PATH"] = "" unless rubygems
    Open3.capture2e(e, FACET, *args, chdir: dir)
  end

  def gem_file(dir, rel, src)
    path = File.join(dir, rel)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, src)
  end

  def test_gemfile_parsing_groups_paths_and_dependencies
    dir = app("parse", <<~GEMFILE, %w[shouty-0.9.0 shouty-1.2.0 tinydep-0.3.0])
      source "https://rubygems.org"
      ruby "3.4.0"

      # the highest installed version that matches: 1.2.0, not 0.9.0
      gem "shouty", "~> 1.0" # pulls in tinydep (a runtime dependency)
      gem("localgem", path: "local/localgem")

      group :development, :test do
        gem "devtool", ">= 0.1", "< 1"
      end
    GEMFILE
    gem_file(dir, "local/localgem/localgem.gemspec", "Gem::Specification.new do |s|\n  s.name = \"localgem\"\n  s.version = \"0.0.7\"\nend\n")
    gem_file(dir, "local/localgem/lib/localgem.rb", "module Localgem\n  def self.hi = \"hi\"\nend\n")
    gem_file(dir, "vendor/gems/devtool-0.1.0/lib/devtool.rb", "module Devtool\nend\n")
    out, st = facet(dir, "gems:check")
    assert st.success?, out
    assert_match "Gemfile: 3 gems, 1 dependency; 1 only in other groups", out
    assert_match(/ok\s+shouty 1\.2\.0: vendor\/gems\/shouty-1\.2\.0/, out)
    refute_match "shouty 0.9.0", out
    assert_match(/ok\s+tinydep 0\.3\.0 \(for shouty\)/, out)
    assert_match(/ok\s+localgem 0\.0\.7: local\/localgem/, out)
    assert_match(/ok\s+devtool 0\.1\.0 \[development, test\]/, out)
    assert_match "All gems can be compiled", out
  end

  def test_versions_requirements_and_the_lockfile
    dir = app("versions", "gem \"shouty\", \"< 1\"\n", %w[shouty-0.9.0 shouty-1.2.0])
    out, st = facet(dir, "gems:check")
    assert st.success?, out
    assert_match "shouty 0.9.0", out
    # Gemfile.lock pins the version
    File.write(File.join(dir, "Gemfile"), "gem \"shouty\"\n")
    File.write(File.join(dir, "Gemfile.lock"), "GEM\n  remote: https://rubygems.org/\n  specs:\n    shouty (0.9.0)\n\nPLATFORMS\n  ruby\n\nDEPENDENCIES\n  shouty\n")
    out, = facet(dir, "gems:check")
    assert_match "shouty 0.9.0", out
    File.delete(File.join(dir, "Gemfile.lock"))
    # nothing installed matches: the exact install command, exit 1
    File.write(File.join(dir, "Gemfile"), "gem \"shouty\", \"~> 2.0\"\n")
    out, st = facet(dir, "gems:check")
    refute st.success?
    assert_match "MISSING  shouty (~> 2.0), needed by Gemfile: installed: 0.9.0, 1.2.0, none matches", out
    assert_match "gem install shouty -v '~> 2.0'", out
    assert_match "vendor/gems/shouty-VERSION/", out
  end

  def test_missing_dependency_and_unsupported_sources
    dir = app("missing", "gem \"shouty\"\ngem \"nosuchgem\", \">= 1.0\"\ngem \"fancy\", github: \"someone/fancy\"\n", %w[shouty-1.2.0])
    out, st = facet(dir, "gems:check")
    refute st.success?
    assert_match "MISSING  tinydep (>= 0.2), needed by shouty: not installed. Install it with `gem install tinydep -v '>= 0.2'`", out
    assert_match "MISSING  nosuchgem (>= 1.0), needed by Gemfile", out
    assert_match "UNSUPPORTED  fancy: `github:` is not supported (Facet never fetches)", out
  end

  def test_refused_constructs_are_reported_with_file_and_line
    dir = app("evil", "gem \"evilgem\", require: false\n", %w[evilgem-0.1.0])
    out, st = facet(dir, "gems:check")
    refute st.success?
    assert_match(/REFUSED\s+evilgem 0\.1\.0: vendor\/gems\/evilgem-0\.1\.0 \(2 files scanned\) -- 2 refused, 2 to check/, out)
    assert_match "refused  lib/evilgem.rb:5  eval of a String", out
    assert_match "refused  lib/evilgem.rb:9  ObjectSpace", out
    assert_match "check    lib/evilgem.rb:13  require of a path computed at run time", out
    assert_match "check    lib/evilgem/dsl.rb:3  method_missing", out
    assert_match "FACET_GEMS_FORCE=1", out
  end

  def test_c_extensions_are_refused_with_the_facet_alternative
    dir = app("cext", "gem \"bcrypt\", \"~> 3.1\"\ngem \"json\"\n", %w[bcrypt-3.9.9])
    out, st = facet(dir, "gems:check")
    refute st.success?
    assert_match "REFUSED  bcrypt 3.9.9: a C extension -- its gemspec declares a C extension (ext/mri/extconf.rb)", out
    assert_match "Built in: has_secure_password is built in", out
    # json is Spinel's own library: no gem on the -I path, a note
    assert_match "json (Spinel): Spinel's own library", out
  end

  def test_build_stops_on_a_refused_gem_before_compiling
    dir = app("stop", "gem \"bcrypt\"\n", %w[bcrypt-3.9.9])
    File.write(File.join(dir, "app.rb"), "require_relative #{File.join(ROOT, "lib/facet").dump}\nFacet.routes do\nend\nFacet.run\n")
    out, st = facet(dir, "build", "app.rb", "-o", "build/app")
    refute st.success?
    assert_match "gems refused (above)", out
    assert_match "REFUSED  bcrypt 3.9.9", out
    refute_match "compile  app.rb", out
    refute File.exist?(File.join(dir, "build/app"))
  end

  def test_an_installed_rubygems_gem_resolves
    skip "rainbow is not installed here" if Gem::Specification.find_all_by_name("rainbow").empty?
    dir = app("rubygems", "gem \"rainbow\", \">= 3.0\"\n", [])
    out, st = facet(dir, "gems:check", rubygems: true)
    assert st.success?, out
    assert_match(/ok\s+rainbow 3\.\d+\.\d+: \/\S+\/gems\/rainbow-3/, out)
  end

  # The slow one: a real Spinel build of a single-file app with a fixture
  # gem (required by the generated manifest: Bundler.require's job), its
  # dependency (required by the app: resolved through -I), and a gem of the
  # :test group that the release build leaves out (evilgem would be refused).
  def test_build_compiles_a_pure_ruby_gem_into_the_binary
    skip "Spinel not found (#{spinel_path})" unless File.executable?(spinel_path)
    dir = app("build", "gem \"shouty\", \"~> 1.0\"\n\ngroup :test do\n  gem \"evilgem\"\nend\n", %w[shouty-1.2.0 tinydep-0.3.0 evilgem-0.1.0])
    File.write(File.join(dir, "app.rb"), <<~RUBY)
      require_relative #{File.join(ROOT, "lib/facet").dump}
      require "tinydep"

      puts Shouty.shout("gems work")
      puts Tinydep.bang("dependency") + " " + Shouty::VERSION

      class PagesController < Facet::Controller
        def index
          render plain: Shouty.whisper("HELLO")
        end
      end

      Facet.routes do
        root "pages#index"
      end

      Facet.run
    RUBY
    out, st = facet(dir, "build", "app.rb", "-o", "build/app")
    assert st.success?, out
    assert_match "gems  shouty 1.2.0, tinydep 0.3.0", out
    refute_match "evilgem", out
    out, st = Open3.capture2e(File.join(dir, "build/app"), "routes", chdir: dir)
    assert st.success?, out
    assert_match "GEMS WORK!\ndependency! 1.2.0\n", out
    assert_match "pages#index", out
  end
end
