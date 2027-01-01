# Gems (cli/gems.rb): Gemfile parsing, resolution from vendor/gems (the
# fixture gems of test/fixtures/gems), Rusp's first-party gems (gems/) and
# the local RubyGems install; the check (`rusp gems:check`: the source
# scan, then Spinel's verdict from a probe compile; refused constructs, C
# extensions with Rusp's alternative, run-time loading, missing gems);
# `rusp build` stopping on a refused gem and mapping Spinel's refusals in a
# gem's file back to the gem; a real build of a single-file app using
# fixture gems and the first-party rusp_hello (test/fixtures/gems/hello), an integration (`bin/app routes`); and a
# full app with `rusp build --report` (size per gem) and per-gem
# telemetry read from GET /rusp/metrics (port 9561).
#
#   ruby test/gems_feature_test.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"
require "net/http"
require "socket"

ROOT = File.expand_path("..", __dir__)
RUSP = File.join(ROOT, "bin/rusp")
FIXTURES = File.join(ROOT, "test/fixtures/gems")
WORK = Dir.mktmpdir("rusp-gems")
CACHE = File.join(WORK, "cache") # probe verdicts (RUSP_CACHE_DIR)
Minitest.after_run { FileUtils.rm_rf(WORK) }

# The Spinel the CLI was built with (cli/config.rb, written by cli/build.sh).
def spinel_path
  cfg = File.join(ROOT, "cli/config.rb")
  return "" unless File.exist?(cfg)
  File.read(cfg)[/^SPINEL = "([^"]*)"/, 1].to_s
end

class GemsTest < Minitest::Test
  def setup
    skip "bin/rusp is not built (SPINEL=... cli/build.sh)" unless File.executable?(RUSP)
    out, = Open3.capture2e(RUSP, "help", "gems:check")
    skip "bin/rusp predates gems:check: rebuild it (cli/build.sh)" unless out.include?("gems:check")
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

  # bin/rusp in dir; RUSP_GEM_PATH="" keeps the machine's gems out unless asked.
  def rusp(dir, *args, rubygems: false, env: {})
    # (test/fixtures/gems/hello, the first-party gem rusp_hello: an integration found as Rusp's own are)
    e = { "RUSP_SKIP_SPINEL_CHECK" => "1", "RUSP_CACHE_DIR" => CACHE, "RUSP_INTEGRATIONS_PATH" => FIXTURES }.merge(env)
    e["RUSP_GEM_PATH"] = "" unless rubygems
    Open3.capture2e(e, RUSP, *args, chdir: dir)
  end

  def need_spinel
    skip "Spinel not found (#{spinel_path})" unless File.executable?(spinel_path)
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
    out, st = rusp(dir, "gems:check", "--fast")
    assert st.success?, out
    assert_match "Gemfile: 3 gems, 1 dependency; 1 only in other groups", out
    assert_match(/ok\s+shouty 1\.2\.0: vendor\/gems\/shouty-1\.2\.0/, out)
    refute_match "shouty 0.9.0", out
    assert_match(/ok\s+tinydep 0\.3\.0 \(for shouty\)/, out)
    assert_match(/ok\s+localgem 0\.0\.7: local\/localgem/, out)
    assert_match(/ok\s+devtool 0\.1\.0 \[development, test\]/, out)
    assert_match "--fast: Spinel was not asked", out
  end

  def test_versions_requirements_and_the_lockfile
    dir = app("versions", "gem \"shouty\", \"< 1\"\n", %w[shouty-0.9.0 shouty-1.2.0])
    out, st = rusp(dir, "gems:check", "--fast")
    assert st.success?, out
    assert_match "shouty 0.9.0", out
    # Gemfile.lock pins the version
    File.write(File.join(dir, "Gemfile"), "gem \"shouty\"\n")
    File.write(File.join(dir, "Gemfile.lock"), "GEM\n  remote: https://rubygems.org/\n  specs:\n    shouty (0.9.0)\n\nPLATFORMS\n  ruby\n\nDEPENDENCIES\n  shouty\n")
    out, = rusp(dir, "gems:check", "--fast")
    assert_match "shouty 0.9.0", out
    File.delete(File.join(dir, "Gemfile.lock"))
    # nothing installed matches: the exact install command, exit 1
    File.write(File.join(dir, "Gemfile"), "gem \"shouty\", \"~> 2.0\"\n")
    out, st = rusp(dir, "gems:check", "--fast")
    refute st.success?
    assert_match "MISSING  shouty (~> 2.0), needed by Gemfile: installed: 0.9.0, 1.2.0, none matches", out
    assert_match "gem install shouty -v '~> 2.0'", out
    assert_match "vendor/gems/shouty-VERSION/", out
  end

  def test_missing_dependency_and_unsupported_sources
    dir = app("missing", "gem \"shouty\"\ngem \"nosuchgem\", \">= 1.0\"\ngem \"fancy\", github: \"someone/fancy\"\n", %w[shouty-1.2.0])
    out, st = rusp(dir, "gems:check", "--fast")
    refute st.success?
    assert_match "MISSING  tinydep (>= 0.2), needed by shouty: not installed. Install it with `gem install tinydep -v '>= 0.2'`", out
    assert_match "MISSING  nosuchgem (>= 1.0), needed by Gemfile", out
    assert_match "UNSUPPORTED  fancy: `github:` is not supported (Rusp never fetches)", out
  end

  def test_refused_constructs_are_reported_with_file_and_line
    dir = app("evil", "gem \"evilgem\", require: false\n", %w[evilgem-0.1.0])
    out, st = rusp(dir, "gems:check", "--fast")
    refute st.success?
    assert_match(/REFUSED\s+evilgem 0\.1\.0: vendor\/gems\/evilgem-0\.1\.0 \(2 files scanned\) -- 2 refused, 2 to check/, out)
    assert_match "refused  lib/evilgem.rb:5  eval of a String", out
    assert_match "refused  lib/evilgem.rb:9  ObjectSpace.each_object", out
    # run-time loading in a method body: the binary holds only what it was
    # compiled with, so the call raises LoadError where it runs (Spinel decides)
    assert_match "check    lib/evilgem.rb:13  require of a path computed at run time in a method body: compiles; the call raises LoadError where it runs", out
    assert_match "check    lib/evilgem/dsl.rb:3  method_missing", out
    assert_match "Rusp supports a gem only if Spinel can compile it into the binary", out
  end

  def test_spinel_is_the_verdict_the_probe
    need_spinel
    dir = app("probe", "gem \"sneaky\"\ngem \"shouty\"\n", %w[sneaky-0.1.0 shouty-1.2.0 tinydep-0.3.0])
    # the scan alone finds nothing to refuse in sneaky
    out, st = rusp(dir, "gems:check", "--fast")
    assert st.success?, out
    out, st = rusp(dir, "gems:check")
    refute st.success?, out
    assert_match "probing  sneaky 0.1.0 with Spinel", out
    assert_match(/REFUSED\s+sneaky 0\.1\.0: vendor\/gems\/sneaky-0\.1\.0 \(1 file scanned; Spinel refuses it\)/, out)
    assert_match(/spinel   lib\/sneaky\.rb:9  Module#define_method in a method body/, out)
    assert_match(/ok\s+shouty 1\.2\.0: vendor\/gems\/shouty-1\.2\.0 \(2 files scanned; Spinel's probe compiles it\)/, out)
    # the verdicts are cached: no probe the second time
    out, = rusp(dir, "gems:check")
    refute_match "probing", out
    assert_match "spinel   lib/sneaky.rb:9", out
    # rusp build reads the cached verdict and stops before compiling
    File.write(File.join(dir, "app.rb"), "require_relative #{File.join(ROOT, "lib/rusp").dump}\nRusp.routes do\nend\nRusp.run\n")
    out, st = rusp(dir, "build", "app.rb", "-o", "build/app")
    refute st.success?
    assert_match "spinel   lib/sneaky.rb:9", out
    refute_match "compile  app.rb", out
  end

  def test_a_build_maps_spinel_refusals_to_the_gem
    need_spinel
    dir = app("mapped", "gem \"sneaky\"\n", %w[sneaky-0.1.0])
    File.write(File.join(dir, "app.rb"), "require_relative #{File.join(ROOT, "lib/rusp").dump}\nputs Sneaky::VERSION\nRusp.routes do\nend\nRusp.run\n")
    # no probe verdict cached: the build's own compile is Spinel's verdict
    out, st = rusp(dir, "build", "app.rb", "-o", "build/app", env: { "RUSP_CACHE_DIR" => File.join(WORK, "empty-cache") })
    refute st.success?
    assert_match "compile  app.rb", out
    assert_match "gems  Spinel refused the build:", out
    assert_match "REFUSED  sneaky 0.1.0: vendor/gems/sneaky-0.1.0", out
    assert_match(/spinel   lib\/sneaky\.rb:9  Module#define_method/, out)
  end

  def test_first_party_gems_are_integrations
    dir = app("firstparty", "gem \"rusp_hello\", \"~> 0.1\"\n", [])
    out, st = rusp(dir, "gems:check")
    assert st.success?, out
    # a first-party gem is an integration (test/fixtures/gems/hello/integration.rusp): no probe, no -I root
    assert_match "ok       rusp_hello 0.1.0: the integration `hello` (test/fixtures/gems/hello), loaded by its integration.rusp, as `rusp integrations` lists it", out
    assert_match "Integrations compiled in: hello (Gemfile)", out
    refute_match "probing", out
    # `rusp integrations` agrees
    out, = rusp(dir, "integrations")
    assert_match(/^hello\s+example first-party gem.*\(Gemfile: gem "rusp_hello"\)/, out)
    # an app's vendored copy comes first (vendor/gems, then the integrations Rusp ships)
    gem_file(dir, "vendor/gems/rusp_hello/rusp_hello.gemspec", "Gem::Specification.new do |s|\n  s.name = \"rusp_hello\"\n  s.version = \"0.1.5\"\nend\n")
    gem_file(dir, "vendor/gems/rusp_hello/integration.rusp", "name hello\nsummary a patched copy\nuse /Rusp::Hello/\ndatabase no\nfile hello.rb\n")
    gem_file(dir, "vendor/gems/rusp_hello/hello.rb", "module Rusp\n  module Hello\n  end\nend\n")
    out, = rusp(dir, "gems:check", "--fast")
    assert_match "ok       rusp_hello 0.1.5: the integration `hello` (vendor/gems/rusp_hello)", out
    # a version requirement is checked against the integration's gemspec
    File.write(File.join(dir, "Gemfile"), "gem \"rusp_hello\", \">= 1.0\"\ngem \"rusp_nothing\"\n")
    out, st = rusp(dir, "gems:check", "--fast")
    refute st.success?
    assert_match "MISSING  rusp_hello (>= 1.0), needed by Gemfile: the integration hello here", out
    assert_match "MISSING  rusp_nothing, needed by Gemfile: no first-party gem or integration named nothing", out
  end

  def test_c_extensions_are_refused_with_the_rusp_alternative
    dir = app("cext", "gem \"bcrypt\", \"~> 3.1\"\ngem \"json\"\n", %w[bcrypt-3.9.9])
    out, st = rusp(dir, "gems:check")
    refute st.success?
    assert_match "REFUSED  bcrypt 3.9.9: a C extension -- its gemspec declares a C extension (ext/mri/extconf.rb)", out
    assert_match "Instead: has_secure_password is built in", out
    refute_match "probing", out # nothing to ask Spinel
    # json is Spinel's own library: no gem on the -I path, a note
    assert_match "json (Spinel): Spinel's own library", out
  end

  # A gem built on the framework API (its gemspec names railties and
  # activesupport) resolves against what Rusp provides: the dependency
  # tree of the real libraries (concurrent-ruby, i18n, zeitwerk, rack...)
  # is not pulled in, and a requirement Rusp's API version does not meet is
  # a conflict.
  def test_framework_api_dependencies_are_provided_by_rusp
    dir = app("provided", "gem \"railsy\"\n", %w[railsy-0.1.0])
    out, st = rusp(dir, "gems:check", "--fast")
    assert st.success?, out
    assert_match(/ok\s+railsy 0\.1\.0: vendor\/gems\/railsy-0\.1\.0 \(5 files scanned\)/, out)
    assert_match "ok       railties (for railsy): provided by Rusp (its 8.1.0 API): Rails::Railtie / Rails::Engine", out
    assert_match "ok       activesupport (for railsy): provided by Rusp (its 8.1.0 API): ActiveSupport::Concern", out
    refute_match(/concurrent-ruby|zeitwerk|i18n|MISSING/, out)
    dir = app("tooold", "gem \"oldrails\"\n", %w[oldrails-0.1.0])
    out, st = rusp(dir, "gems:check", "--fast")
    refute st.success?
    assert_match "CONFLICT  activesupport: oldrails needs < 7; Rusp provides its 8.1.0 API", out
  end

  # The real build: the gem's `require "active_support"`, `require
  # "rails/railtie"` and `require "active_support/core_ext/object/blank"`
  # resolve to lib/rusp/provided (the last through a generated one-line
  # file), its initializer and on_load hook run at boot, and its concern
  # is mixed into the app's controller.
  def test_build_runs_a_gem_on_the_provided_framework_api
    need_spinel
    dir = app("providedbuild", "gem \"railsy\"\n", %w[railsy-0.1.0])
    File.write(File.join(dir, "app.rb"), <<~RUBY)
      require_relative #{File.join(ROOT, "lib/rusp").dump}

      class PagesController < Rusp::Controller
        include Railsy::Greeting

        def index
          render plain: "\#{railsy_greeting}; \#{railsy_blank?("  ")}; \#{Railsy.booted}"
        end
      end

      Rusp.routes do
        root "pages#index"
      end

      puts Railsy.booted if ARGV[0] == "routes"
      Rusp.run
    RUBY
    out, st = rusp(dir, "build", "app.rb", "-o", "build/app")
    assert st.success?, out
    assert File.exist?(File.join(dir, "build/provided/active_support/core_ext/object/blank.rb")), "the generated feature file"
    out, st = Open3.capture2e(File.join(dir, "build/app"), "routes", chdir: dir)
    assert st.success?, out
    assert_match "initializer ran, hook ran on the controller base", out
  end

  # The framework's instrumentation events (lib/rusp/support/request_log.rb)
  # reach a gem's ActiveSupport::Notifications subscribers, by name or by
  # Regexp, with the payload keyed by Symbols; a block of one parameter
  # gets an Event.
  def test_framework_events_reach_activesupport_subscribers
    need_spinel
    dir = app("logsubbuild", "gem \"logsub\"\n", %w[logsub-0.1.0])
    File.write(File.join(dir, "app.rb"), <<~RUBY)
      require_relative #{File.join(ROOT, "lib/rusp").dump}

      class PagesController < Rusp::Controller
        def index
          render plain: "ok"
        end
      end

      Rusp.routes do
        root "pages#index"
      end

      if ARGV[0] == "routes"
        Rusp::RequestLog.publish("process_action.action_controller", { "controller" => "PagesController", "action" => "index", "status" => 200 }, 1500)
        Rusp::RequestLog.publish("sql.active_record", { "sql" => "SELECT 1", "name" => "Post Load" }, 200)
        Rusp::RequestLog.publish("render_template.action_view", { "identifier" => "app/views/pages/index.html.erb" }, 100)
        puts Logsub.seen.join("|")
      end
      Rusp.run
    RUBY
    out, st = rusp(dir, "build", "app.rb", "-o", "build/app")
    assert st.success?, out
    out, st = Open3.capture2e(File.join(dir, "build/app"), "routes", chdir: dir)
    assert st.success?, out
    assert_match "process_action.action_controller PagesController#index 200 true|sql.active_record Post Load true", out
    refute_match "render_template", out, "no subscriber of that name"
  end

  # A package whose integration.rusp `provides` a gem wins over a copy of
  # the gem itself (until the gem compiles with Rusp as it is): the Gemfile
  # line stays as written, nothing of the gem is resolved (its dependency
  # neither), and naming it turns the package on.
  # A package marked `deprecated` gives way to an installed copy of its
  # gem; where the gem is not installed it still answers the Gemfile line,
  # with a warning naming the release it goes in.
  def test_a_deprecated_package_gives_way_to_the_gem
    ints = { "RUSP_INTEGRATIONS_PATH" => File.join(ROOT, "test/fixtures/integrations") }
    dir = app("deprecatedpkg", "gem \"tinydep\"\n", %w[tinydep-0.3.0])
    out, st = rusp(dir, "gems:check", "--fast", env: ints)
    assert st.success?, out
    assert_match(/ok\s+tinydep 0\.3\.0: vendor\/gems\/tinydep-0\.3\.0/, out)
    refute_match "deprecated", out
    FileUtils.rm_rf(File.join(dir, "vendor/gems/tinydep-0.3.0"))
    out, st = rusp(dir, "gems:check", "--fast", env: ints)
    assert st.success?, out
    assert_match(/ok\s+tinydep [\w.]+: the integration `tinypkg`/, out)
    assert_match "resolves to Rusp's stand-in (test/fixtures/integrations/tinypkg), which goes in 0.1.0.alpha7: install the gem (gem install tinydep)", out
  end

  def test_a_provided_package_wins_over_the_gem
    dir = app("providespkg", "gem \"shouty\", \"~> 1.0\"\n", %w[shouty-1.2.0 tinydep-0.3.0])
    out, st = rusp(dir, "gems:check", "--fast", env: { "RUSP_INTEGRATIONS_PATH" => File.join(ROOT, "test/fixtures/integrations") })
    assert st.success?, out
    assert_match(/ok\s+shouty [\w.]+: the integration `shoutpkg`/, out)
    refute_match "tinydep", out
    assert_match "Integrations compiled in: shoutpkg (Gemfile)", out
  end

  # Load hooks that mix a module into a framework class, and Zeitwerk
  # loaders, are resolved by the build from the gem's source: it compiles a
  # lowered copy (build/gems_lowered/), line for line, where the hook's
  # mixin line is `nil` and the loader's setup requires a generated file of
  # the loader's files (ignored ones left out, superclasses first, the
  # namespace a directory stands for made a module).
  def test_hook_mixins_and_zeitwerk_loaders_are_lowered
    dir = app("lowered", "gem \"hooky\"\ngem \"zeity\"\n", %w[hooky-0.1.0 zeity-0.1.0])
    out, st = rusp(dir, "gems:check", "--fast")
    assert st.success?, out
    assert_match "ok       zeitwerk (for zeity): provided by Rusp (its 2.7.0 API)", out
    refute_match "tasks/release.rb", out
    railtie = File.read(File.join(dir, "build/gems_lowered/hooky-0.1.0/lib/hooky/railtie.rb"))
    assert_match "nil # placed by rusp build: ActionController::Base.include", railtie
    assert_equal File.read(File.join(dir, "vendor/gems/hooky-0.1.0/lib/hooky/railtie.rb")).lines.size, railtie.lines.size
    gen = File.read(File.join(dir, "build/gems_lowered/zeity-0.1.0/lib/rusp_zeitwerk_zeity.rb"))
    assert_match "module Zeity; module Shapes; end; end", gen
    assert_operator gen.index("require \"zeity/shapes/base\"").to_i, :<, gen.index("require \"zeity/shapes/square\"").to_i
    refute_match "tasks", gen
    assert_match "require \"rusp_zeitwerk_zeity\" # loader.setup", File.read(File.join(dir, "build/gems_lowered/zeity-0.1.0/lib/zeity.rb"))
  end

  # The Rails API shapes a gem written for Rails uses, lowered at build
  # time on their lines: x.try(:name) of a literal name, `helper Mod` in a
  # concern, request.headers["X-Name"], and a superclass named by a
  # configuration's literal default.
  def test_rails_api_shapes_are_lowered
    dir = app("railapi", "gem \"railapi\"\n", %w[railapi-0.1.0])
    out, st = rusp(dir, "gems:check", "--fast")
    assert st.success?, out
    ctrl = File.read(File.join(dir, "build/gems_lowered/railapi-0.1.0/lib/railapi/controller.rb"))
    assert_match "include ::Railapi::Helper", ctrl
    assert_match 'request["X-Railapi"]', ctrl
    assert_match "prop.then { |rusp_try| rusp_try.nil? || !rusp_try.respond_to?(:deferred?) ? nil : rusp_try.deferred? }", ctrl
    assert_match "prop&.then { |rusp_try| rusp_try.nil? || !rusp_try.respond_to?(:once?) ? nil : rusp_try.once? }", ctrl
    refute_match ".try(", ctrl
    assert_match "x.to_json.then { |rusp_s| Rusp.raw(rusp_s) }", ctrl
    assert_match 'session.rusp_set_value(:railapi, { "v" => v }) if v', ctrl
    assert_match "session.rusp_set_value(:railapi_seen, session.rusp_value(:railapi_seen) || (1))", ctrl
    assert_match 'cookies.set("RAILAPI", v.to_s, httponly: false)', ctrl
    assert_match "(request.format == :html) && session.rusp_value(:railapi).present?", ctrl
    # (a callback block inside a method closes over its arguments: left for the provided API, a Proc)
    assert_match(/^        before_action do\n          @railapi = data\n/, ctrl)
    assert_equal File.read(File.join(dir, "vendor/gems/railapi-0.1.0/lib/railapi/controller.rb")).lines.size, ctrl.lines.size
    base = File.read(File.join(dir, "build/gems_lowered/railapi-0.1.0/lib/railapi/base.rb"))
    assert_match "class BaseController < ::ApplicationController", base
  end

  # ActiveSupport's Hash and Array extensions (lib/rusp/provided/hash_ext.rb),
  # as gems call them.
  def test_hash_extensions
    code = <<~RUBY
      require #{File.join(ROOT, "lib/rusp/provided/hash_ext").dump}
      require #{File.join(ROOT, "lib/rusp/support/compact_blank").dump}
      h = { "a" => 1, b: { "c" => [{ "d" => 2 }] } }
      p h.symbolize_keys.keys, h.deep_symbolize_keys, h.deep_stringify_keys
      p({ a: { b: 1, c: 2 } }.deep_merge({ a: { c: 3 }, d: 4 }))
      p({ a: 1 }.deep_merge({ a: 2 }) { |_k, x, y| x + y })
      p({ a: 1 }.with_defaults(a: 2, b: 3))
      x = { a: 1, b: 2, c: 3 }
      p x.extract!(:a, :z), x
      args = [1, { k: 2 }]
      p args.extract_options!, args
      p ["a", "", nil, "b"].compact_blank!, { a: "", b: 1 }.compact_blank!
    RUBY
    out, st = Open3.capture2e(RbConfig.ruby, "-e", code)
    assert st.success?, out
    assert_equal [
      '[:a, :b]',
      '{a: 1, b: {c: [{d: 2}]}}',
      '{"a" => 1, "b" => {"c" => [{"d" => 2}]}}',
      '{a: {b: 1, c: 3}, d: 4}',
      '{a: 3}',
      '{a: 1, b: 3}',
      '{a: 1}',
      '{b: 2, c: 3}',
      '{k: 2}',
      '[1]',
      '["a", "b"]',
      '{b: 1}'
    ], out.lines.map(&:chomp)
  end

  def test_build_runs_lowered_hooks_and_zeitwerk_gems
    need_spinel
    dir = app("loweredbuild", "gem \"hooky\"\ngem \"zeity\"\n", %w[hooky-0.1.0 zeity-0.1.0])
    File.write(File.join(dir, "app.rb"), <<~RUBY)
      require_relative #{File.join(ROOT, "lib/rusp").dump}

      class PagesController < Rusp::Controller
        def index
          render plain: hooky_greeting
        end
      end

      Rusp.routes do
        root "pages#index"
      end

      puts Zeity.hello if ARGV[0] == "routes"
      Rusp.run
    RUBY
    out, st = rusp(dir, "build", "app.rb", "-o", "build/app")
    assert st.success?, out
    # the concern's before_action reaches the controller's generated dispatch
    assert_match "when \"hooky_mark\" then", File.read(File.join(dir, "build/app.dispatch.rb"))
    out, st = Open3.capture2e(File.join(dir, "build/app"), "routes", chdir: dir)
    assert st.success?, out
    assert_match "square of 3: 9 api", out
    port = (ENV["RUSP_TEST_PORT"] || "12600").to_i + 11
    pid = Process.spawn({ "PORT" => port.to_s, "RUSP_WORKERS" => "0" }, File.join(dir, "build/app"), chdir: dir, out: File::NULL, err: File::NULL)
    begin
      body = nil
      40.times do
        body = (Net::HTTP.get(URI("http://127.0.0.1:#{port}/")) rescue nil)
        break if body
        sleep 0.25
      end
      assert_equal "hooked into PagesController, marked by its before_action", body
    ensure
      Process.kill("TERM", pid)
      Process.wait(pid)
    end
  end

  # mattr_accessor / mattr_reader in a gem: lowered at build time into the
  # class variables and their readers and writers (cli/lowering.rb).
  def test_module_attributes
    need_spinel
    dir = app("mattrbuild", "gem \"mattry\"\n", %w[mattry-0.1.0])
    File.write(File.join(dir, "app.rb"), <<~RUBY)
      require_relative #{File.join(ROOT, "lib/rusp").dump}

      if ARGV[0] == "routes"
        puts Mattry.text
        Mattry.greeting = "hello"
        puts Mattry.text
      end
      Rusp.routes do
      end
      Rusp.run
    RUBY
    out, st = rusp(dir, "build", "app.rb", "-o", "build/app")
    assert st.success?, out
    out, st = Open3.capture2e(File.join(dir, "build/app"), "routes", chdir: dir)
    assert st.success?, out
    assert_match "hi from mattry\nhello from mattry", out
  end

  # `.compare_by_identity` on a Hash the gem's file shows is keyed by
  # classes (built from a literal list of constants, looked up by `x.class`):
  # dropped, the lookups unchanged. On one keyed by Strings: left, and
  # Spinel refuses it at its line (equal strings would collapse otherwise).
  def test_identity_hash_keyed_by_classes_is_lowered
    need_spinel
    dir = app("identyok", "gem \"identy\"\n", %w[identy-0.1.0])
    File.write(File.join(dir, "app.rb"), <<~RUBY)
      require_relative #{File.join(ROOT, "lib/rusp").dump}
      require "identy/classes"

      puts [Identy.plain?("x"), Identy.plain?(1), Identy.plain?(nil), Identy.plain?(1.5)].inspect if ARGV[0] == "check"
      Rusp.routes do
      end
      Rusp.run unless ARGV[0] == "check"
    RUBY
    out, st = rusp(dir, "build", "app.rb", "-o", "build/app")
    assert st.success?, out
    run, st = Open3.capture2e(File.join(dir, "build/app"), "check", chdir: dir)
    assert st.success?, run
    assert_match "[true, true, true, false]", run
  end

  def test_identity_hash_keyed_by_strings_is_refused_at_its_line
    need_spinel
    dir = app("identyno", "gem \"identy\"\n", %w[identy-0.1.0])
    File.write(File.join(dir, "app.rb"), <<~RUBY)
      require_relative #{File.join(ROOT, "lib/rusp").dump}
      require "identy/strings"

      puts Identy.seen("a").inspect if ARGV[0] == "check"
      Rusp.routes do
      end
      Rusp.run unless ARGV[0] == "check"
    RUBY
    out, st = rusp(dir, "build", "app.rb", "-o", "build/app")
    refute st.success?, out
    assert_match(/identy\/strings\.rb:2.*compare_by_identity/, out)
  end

  # ---- bcrypt: provided by Rusp, compatible with bcrypt-ruby 3.1 -------------
  #
  # `gem "bcrypt"` resolves to lib/rusp/provided/bcrypt.rb (no C-extension
  # build). Its hashes are bcrypt-ruby's both ways: the binary reads hashes
  # bcrypt-ruby 3.1.22 made (test/fixtures/bcrypt_ruby_vectors.rb), and
  # bcrypt-ruby reads the binary's (checked when the gem loads here).
  BCRYPT_VECTORS = File.join(ROOT, "test/fixtures/bcrypt_ruby_vectors.rb")
  $bcrypt_run = nil

  # The binary's report, built once: "READ <ok> <version> <cost> <kind>" per
  # bcrypt-ruby hash, "MADE <version> <cost> <kind> <secret dump> <hash>"
  # per hash it makes, then the API's answers.
  def bcrypt_report
    return $bcrypt_run if $bcrypt_run
    need_spinel
    dir = app("bcryptprov", "gem \"bcrypt\"\n", [])
    FileUtils.cp(BCRYPT_VECTORS, File.join(dir, "vectors.rb"))
    File.write(File.join(dir, "app.rb"), <<~'RUBY')
      require_relative "RUSP_LIB"
      require "bcrypt"
      require_relative "vectors"

      def kind(s)
        s.empty? ? "empty" : (s.bytesize > 72 ? "long" : (s.bytesize == 72 ? "max" : "plain"))
      end

      if ARGV[0] == "check"
        VECTORS.each do |s, h|
          pw = BCrypt::Password.new(h)
          # (past 72 bytes nothing counts: a longer secret with the same first 72 matches)
          ok = pw == s && pw.is_password?(s) && (s.bytesize >= 72 ? pw == s + "x" : !(pw == s + "x")) && BCrypt::Engine.hash_secret(s, pw.salt) == h
          ok = !(pw == s[0, s.size - 1].to_s) if ok && s.bytesize <= 72 && !s.empty?
          puts "READ #{ok} #{pw.version} #{pw.cost} #{kind(s)}"
          made = BCrypt::Engine.hash_secret(s, BCrypt::Engine.generate_salt(pw.cost).sub("$2a$", "$#{pw.version}$"))
          puts "MADE #{pw.version} #{pw.cost} #{kind(s)} #{s.dump} #{made}"
        end
        p1 = BCrypt::Password.create("password", cost: 4)
        puts "CREATE #{p1.cost} #{p1.version} #{p1.salt.size} #{p1.checksum.size} #{p1 == "password"} #{p1.is_password?("nope")} #{p1.to_str.is_a?(String)} #{p1.to_s.size} #{p1.to_s == p1.salt + p1.checksum}"
        puts "CONSTS #{BCrypt::Engine::DEFAULT_COST} #{BCrypt::Engine::MIN_COST} #{BCrypt::Engine::MAX_COST} #{BCrypt::Engine.cost}"
        BCrypt::Engine.cost = 5
        puts "COSTSET #{BCrypt::Engine.cost} #{BCrypt::Password.create("a").cost}"
        BCrypt::Engine.cost = nil
        puts "SALT #{BCrypt::Engine.generate_salt(3)[0, 7]} #{BCrypt::Engine.generate_salt(4).size} #{BCrypt::Engine.valid_salt?("$2a$04$" + "a" * 22)} #{BCrypt::Engine.valid_salt?("$2a$4$abc")} #{BCrypt::Engine.valid_salt?("$2a$04$" + "a" * 21)} #{BCrypt::Password.valid_hash?("plain")}"
        begin
          BCrypt::Password.new("bad")
        rescue BCrypt::Errors::InvalidHash => e
          puts "ERR InvalidHash #{e.message} #{e.is_a?(BCrypt::Error)}"
        end
        begin
          BCrypt::Engine.hash_secret("x", "bad")
        rescue BCrypt::Errors::InvalidSalt => e
          puts "ERR InvalidSalt #{e.message}"
        end
        begin
          BCrypt::Engine.generate_salt(0)
        rescue BCrypt::Errors::InvalidCost => e
          puts "ERR InvalidCost #{e.message}"
        end
        begin
          BCrypt::Password.create("x", cost: 32)
        rescue ArgumentError
          puts "ERR ArgumentError"
        end
      end
      Rusp.routes do
      end
      Rusp.run unless ARGV[0] == "check"
    RUBY
    File.write(File.join(dir, "app.rb"), File.read(File.join(dir, "app.rb")).sub("RUSP_LIB", File.join(ROOT, "lib/rusp")))
    out, st = rusp(dir, "build", "app.rb", "-o", "build/app")
    assert st.success?, out
    run, st = Open3.capture2e(File.join(dir, "build/app"), "check", chdir: dir)
    assert st.success?, run
    $bcrypt_run = [out, run]
  end

  def bcrypt_read(pattern)
    lines = bcrypt_report[1].lines.grep(/\AREAD /).select { |l| l.match?(pattern) }
    refute_empty lines
    lines.each { |l| assert l.start_with?("READ true "), l }
  end

  # bcrypt-ruby, when it loads here: it reads the binary's hashes.
  def bcrypt_made(pattern)
    lines = bcrypt_report[1].lines.grep(/\AMADE /).select { |l| l.match?(pattern) }
    refute_empty lines
    begin
      require "bcrypt"
    rescue LoadError
      skip "the bcrypt gem is not installed here: bcrypt-ruby's side unchecked"
    end
    lines.each do |l|
      m = l.chomp.match(/\AMADE \S+ \S+ \S+ (".*") (\S+)\z/)
      secret = m[1].undump
      assert ::BCrypt::Password.new(m[2]) == secret, l
      assert_equal secret.bytesize < 72, !(::BCrypt::Password.new(m[2]) == secret + "x"), l
    end
  end

  def test_bcrypt_provided_resolves_without_a_c_extension
    out = bcrypt_report[0]
    assert_match(/gems\s+bcrypt\n/, out)
    refute_match(/C extension|REFUSED/, out)
  end

  def test_bcrypt_2a_hashes_both_ways
    bcrypt_read(/ 2a /)
    bcrypt_made(/\AMADE 2a /)
  end

  def test_bcrypt_2b_hashes_both_ways
    bcrypt_read(/ 2b /)
    bcrypt_made(/\AMADE 2b /)
  end

  def test_bcrypt_costs_4_to_12_both_ways
    (4..12).each do |c|
      bcrypt_read(/ #{c} \w+\n\z/)
      bcrypt_made(/\AMADE \S+ #{c} /)
    end
  end

  def test_bcrypt_secret_longer_than_72_bytes
    bcrypt_read(/ long\n\z/)
    bcrypt_read(/ max\n\z/)
    bcrypt_made(/ long /)
  end

  def test_bcrypt_empty_secret
    bcrypt_read(/ empty\n\z/)
    bcrypt_made(/ empty /)
  end

  def test_bcrypt_api
    run = bcrypt_report[1]
    assert_match "CREATE 4 2a 29 31 true false true 60 true", run
    assert_match "CONSTS 12 4 31 12", run
    assert_match "COSTSET 5 5", run
    assert_match "SALT $2a$04$ 29 true false false false", run
    assert_match "ERR InvalidHash invalid hash true", run
    assert_match "ERR InvalidSalt invalid salt", run
    assert_match "ERR InvalidCost cost must be numeric and > 0", run
    assert_match "ERR ArgumentError", run
  end

  # A gem's settings on the application's configuration, read and written
  # by method (config.configy.greeting = "hello", opts.name!): the build
  # gives the settings class a reader, writer and bang reader for each name
  # the app and its gems use (cli/lowering.rb), no method_missing.
  def test_settings_by_method_without_method_missing
    need_spinel
    dir = app("optionsbuild", "gem \"configy\"\n", %w[configy-0.1.0])
    File.write(File.join(dir, "app.rb"), <<~RUBY)
      require_relative #{File.join(ROOT, "lib/rusp").dump}

      class PagesController < Rusp::Controller
        def index
          render plain: Configy.greeting
        end
      end

      Rusp.routes do
        root "pages#index"
      end

      puts Configy.greeting if ARGV[0] == "routes"
      Rusp.run
    RUBY
    out, st = rusp(dir, "build", "app.rb", "-o", "build/app")
    assert st.success?, out
    main = File.read(File.join(dir, "build/app.main.rb"))
    assert_match "def greeting = self[\"greeting\"]", main
    assert_match "def name!", main
    refute_includes File.read(File.join(ROOT, "lib/rusp/provided/active_support.rb")), "def method" + "_missing" # (no catch-all reader)
    out, st = Open3.capture2e(File.join(dir, "build/app"), "routes", chdir: dir)
    assert st.success?, out
    assert_match "hello, configy (nil)", out
  end

  # Callbacks, rescue_from handlers and etags given as blocks (with only:,
  # if: and a lambda) become methods the generated dispatch calls by name
  # (cli/lowering.rb, the same line); a renderer a gem registers answers
  # `render name: obj`.
  def test_block_callbacks_handlers_etags_and_renderers
    need_spinel
    dir = app("blocks", "gem \"railsy\"\n", %w[railsy-0.1.0])
    File.write(File.join(dir, "app.rb"), <<~RUBY)
      require_relative #{File.join(ROOT, "lib/rusp").dump}

      class PagesController < Rusp::Controller
        before_action(only: :index) { @log = +"before" }
        before_action :mark, if: -> { params[:mark] == "1" }
        around_action do |c, action|
          (@log ||= +"") << ",around"
          action.call
        end
        rescue_from ArgumentError do |e|
          render plain: "rescued \#{e.message}", status: 422
        end
        rescue_from KeyError, with: ->(e) { render plain: "key", status: 409 }
        etag { "v1" }

        def index
          render plain: @log
        end

        def boom
          raise ArgumentError, "bad"
        end

        def missing
          raise KeyError, "k"
        end

        def shout
          render shout: "quiet", status: 201
        end

        def cached
          render plain: "fresh" if stale?(etag: "page")
        end

        def who
          before = Railsy::Current.who.inspect
          Railsy::Current.who = params[:who]
          render plain: "\#{before} \#{Railsy::Current.who}"
        end

        private

        def mark
          @log << ",marked"
        end
      end

      Rusp.routes do
        get "/", to: "pages#index"
        get "/boom", to: "pages#boom"
        get "/missing", to: "pages#missing"
        get "/shout", to: "pages#shout"
        get "/cached", to: "pages#cached"
        get "/who", to: "pages#who"
      end

      Rusp.run
    RUBY
    out, st = rusp(dir, "build", "app.rb", "-o", "build/app")
    assert st.success?, out
    port = (ENV["RUSP_TEST_PORT"] || "12600").to_i + 13
    pid = Process.spawn({ "PORT" => port.to_s, "RUSP_WORKERS" => "0" }, File.join(dir, "build/app"), chdir: dir, out: File::NULL, err: File::NULL)
    begin
      40.times do
        break if (Net::HTTP.get_response(URI("http://127.0.0.1:#{port}/up")) rescue nil)
        sleep 0.25
      end
      get = ->(path, h = {}) { Net::HTTP.start("127.0.0.1", port) { |http| http.get(path, h) } }
      assert_equal "before,around", get.("/").body
      assert_equal "before,marked,around", get.("/?mark=1").body
      r = get.("/boom")
      assert_equal ["422", "rescued bad"], [r.code, r.body]
      r = get.("/missing")
      assert_equal ["409", "key"], [r.code, r.body]
      r = get.("/shout")
      assert_equal ["201", "QUIET!"], [r.code, r.body]
      r = get.("/cached")
      assert_equal "fresh", r.body
      tag = r["ETag"].to_s
      refute_empty tag
      assert_equal "304", get.("/cached", { "If-None-Match" => tag }).code
      # a gem's CurrentAttributes: per request, empty as each begins
      assert_equal "nil a", get.("/who?who=a").body
      assert_equal "nil b", get.("/who?who=b").body
    ensure
      Process.kill("TERM", pid)
      Process.wait(pid)
    end
  end

  # Lines the source scan read as mixins or run-time loading that are not:
  # an object's own method named prepend, a `K.singleton_class.prepend(M)`
  # and a `K.include M` on constants, `included`/`include_private` words,
  # an autoload whose path is on the next line.
  def test_scan_reads_methods_named_like_mixins_as_calls
    dir = app("mixnames", "gem \"mixnames\"\n", %w[mixnames-0.1.0])
    out, st = rusp(dir, "gems:check", "--fast")
    assert st.success?, out
    assert_match(/ok\s+mixnames 0\.1\.0: vendor\/gems\/mixnames-0\.1\.0 \(2 files scanned\)$/, out)
    refute_match "refused", out
  end

  # A C extension whose C stays within the part of CRuby's C API Spinel
  # implements is compiled by Spinel's C-extension layer (its recipe read
  # from extconf.rb: the feature, the sources, `$defs`) and linked into the
  # binary with the gem's Ruby; one that uses more stays refused, with the
  # compiler's complaint.
  def test_c_extensions_compile_through_spinels_c_extension_layer
    need_spinel
    skip "this Spinel has no C-extension layer (bin/spinel-cext-build)" unless File.executable?(File.join(File.dirname(spinel_path), "bin/spinel-cext-build"))
    dir = app("cextok", "gem \"tinyc\"\ngem \"needsgvl\"\n", %w[tinyc-0.1.0 needsgvl-0.1.0])
    out, st = rusp(dir, "gems:check", "--fast")
    refute st.success?
    assert_match(/ok\s+tinyc 0\.1\.0: vendor\/gems\/tinyc-0\.1\.0 \(1 file scanned; its C extension compiled by Spinel's C-extension layer\)/, out)
    assert_match(/REFUSED  needsgvl 0\.1\.0: a C extension -- its gemspec declares a C extension \(ext\/needsgvl\/extconf\.rb\); Spinel's C-extension layer does not compile it yet: .*rb_fiber_current/, out)
    File.write(File.join(dir, "Gemfile"), "gem \"tinyc\"\n")
    File.write(File.join(dir, "app.rb"), <<~RUBY)
      require_relative #{File.join(ROOT, "lib/rusp").dump}
      puts "\#{Tinyc.greeting}: \#{Tinyc.sum([1, 2, 3])} \#{Tinyc.scale(4)}" if ARGV[0] == "routes"
      Rusp.routes do
      end
      Rusp.run
    RUBY
    out, st = rusp(dir, "build", "app.rb", "-o", "build/app")
    assert st.success?, out
    out, st = Open3.capture2e(File.join(dir, "build/app"), "routes", chdir: dir)
    assert st.success?, out
    assert_match "hello from C: 6 40", out
  end

  def test_database_driver_gems_are_refused_with_the_built_in_adapter
    # not installed here: refused by name, no install hint for a gem that would be refused
    dir = app("dbgems", "gem \"sqlite3\", \"~> 2.0\"\ngem \"pg\"\ngem \"mysql2\"\ngem \"trilogy\"\n", [])
    out, st = rusp(dir, "gems:check", "--fast")
    refute st.success?
    assert_match "REFUSED  sqlite3: a C extension -- a C extension written against CRuby's C API", out
    assert_match "Instead: add gem \"rusp_sqlite\"", out
    assert_match "REFUSED  pg: a C extension", out
    assert_match "Instead: add gem \"rusp_pg\"", out
    assert_match "REFUSED  mysql2: a C extension", out
    assert_match "REFUSED  trilogy: a C extension", out
    refute_match "gem install", out
    # the copies installed here (precompiled or with ext/): refused for what they ship
    skip "sqlite3 and pg are not installed here" if Gem::Specification.find_all_by_name("sqlite3").empty? || Gem::Specification.find_all_by_name("pg").empty?
    File.write(File.join(dir, "Gemfile"), "gem \"sqlite3\"\ngem \"pg\"\n")
    out, st = rusp(dir, "gems:check", "--fast", rubygems: true)
    refute st.success?
    assert_match(/REFUSED  sqlite3 [\w.]+: a C extension -- (it ships a compiled library|its gemspec declares a C extension|it has an ext\/ directory)/, out)
    assert_match(/REFUSED  pg [\w.]+: a C extension -- (it ships a compiled library|its gemspec declares a C extension|it has an ext\/ directory)/, out)
  end

  def test_the_gemfile_names_the_database_adapter
    dir = app("adapters", "", [])
    File.delete(File.join(dir, "Gemfile"))
    gem_file(dir, "config/database.yml", "development:\n  adapter: postgresql\n  database: shop\ntest:\n  adapter: sqlite3\n  database: db/test.sqlite3\n")
    out, st = rusp(dir, "gems:check", "--fast")
    refute st.success?
    assert_match "ADAPTER  config/database.yml uses postgresql, but the Gemfile has no gem \"rusp_pg\"", out
    assert_match "ADAPTER  config/database.yml uses sqlite3, but the Gemfile has no gem \"rusp_sqlite\"", out
    out, st = rusp(dir, "gems:check", "--fast", "--fix")
    assert st.success?, out
    assert_match "fixed  Gemfile: added gem \"rusp_pg\" (the postgresql adapter)", out
    assert_equal "gem \"rusp_pg\"\ngem \"rusp_sqlite\"\n", File.read(File.join(dir, "Gemfile"))
    assert_match(/ok\s+rusp_pg \d[\w.]*: the integration `pg` \(gems\/rusp_pg\)/, out) # (a prerelease too: 0.1.0.alpha2)
    # a driver gem's line: refused, and --fix puts the adapter gem in its place
    File.write(File.join(dir, "Gemfile"), "gem \"pg\", \"~> 1.5\" # the database\ngem \"sqlite3\"\n")
    out, st = rusp(dir, "gems:check", "--fast")
    refute st.success?
    assert_match "the Gemfile names pg, a C extension Spinel cannot compile: gem \"rusp_pg\" takes its place", out
    out, st = rusp(dir, "gems:check", "--fast", "--fix")
    assert st.success?, out
    assert_equal "gem \"rusp_pg\"\ngem \"rusp_sqlite\"\n", File.read(File.join(dir, "Gemfile"))
  end

  # rubocop and friends, web-console, listen/spring: Rusp's development gems
  # take their place, in their group (DEV_GEMS, cli/gems.rb)
  def test_development_gems_take_the_place_of_the_ones_they_replace
    dir = app("devgems", <<~GEMFILE, [])
      gem "rusp_sqlite"

      group :development, :test do
        gem "rubocop-rails-omakase", require: false
        gem "brakeman", require: false
      end

      group :development do
        gem "web-console"
        gem "spring", group: :development
      end
    GEMFILE
    out, st = rusp(dir, "gems:check", "--fast")
    refute st.success?
    assert_match "DEVGEM   the Gemfile names rubocop-rails-omakase: gem \"rusp_linter\" does that job for a Rusp app", out
    assert_match "DEVGEM   the Gemfile names web-console: gem \"rusp_console\"", out
    out, st = rusp(dir, "gems:check", "--fix", "--fast")
    assert st.success?, out
    assert_match "removed gem \"brakeman\" (gem \"rusp_linter\" is there)", out
    assert_match "removed gem \"spring\" (rusp server reloads on save)", out
    assert_equal "gem \"rusp_sqlite\"\n\ngroup :development, :test do\n  gem \"rusp_linter\"\nend\n\ngroup :development do\n" \
                 "  gem \"rusp_console\"\nend\n", File.read(File.join(dir, "Gemfile"))
    assert_match "2 only in other groups (development, test)", out
  end

  def test_a_build_needs_the_adapter_gem_database_yml_uses
    dir = app("adapterbuild", "gem \"rusp_sqlite\"\n", [])
    gem_file(dir, "config/routes.rb", "Rusp.routes do\nend\n")
    gem_file(dir, "app/models/note.rb", "class Note < ActiveRecord::Base\nend\n")
    gem_file(dir, "config/database.yml", "production:\n  adapter: mysql2\n  database: shop\n")
    out, st = rusp(dir, "build")
    refute st.success?
    assert_match "config/database.yml uses mysql2, but the Gemfile has no gem \"rusp_mysql\": add it", out
    refute_match "compile  ", out
  end

  def test_new_apps_name_their_adapter_gem
    out, st = rusp(WORK, "new", "pgshop", "--database=postgresql")
    assert st.success?, out
    pg = File.join(WORK, "pgshop")
    assert_match "gem \"rusp_pg\"", File.read(File.join(pg, "Gemfile"))
    assert_match "adapter: postgresql", File.read(File.join(pg, "config/database.yml"))
    out, st = rusp(WORK, "new", "liteshop")
    assert st.success?, out
    lite = File.join(WORK, "liteshop")
    assert_match "gem \"rusp_sqlite\"", File.read(File.join(lite, "Gemfile"))
    refute File.exist?(File.join(lite, "config/database.yml")), "SQLite needs no database.yml"
    out, = rusp(lite, "gems:check", "--fast")
    assert_match(/ok\s+rusp_sqlite \d[\w.]*: the integration `sqlite`/, out)
  end

  def test_build_stops_on_a_refused_gem_before_compiling
    dir = app("stop", "gem \"bcrypt\"\n", %w[bcrypt-3.9.9])
    File.write(File.join(dir, "app.rb"), "require_relative #{File.join(ROOT, "lib/rusp").dump}\nRusp.routes do\nend\nRusp.run\n")
    out, st = rusp(dir, "build", "app.rb", "-o", "build/app")
    refute st.success?
    assert_match "gems refused (above)", out
    assert_match "REFUSED  bcrypt 3.9.9", out
    refute_match "compile  app.rb", out
    refute File.exist?(File.join(dir, "build/app"))
  end

  def test_an_installed_rubygems_gem_resolves
    skip "rainbow is not installed here" if Gem::Specification.find_all_by_name("rainbow").empty?
    dir = app("rubygems", "gem \"rainbow\", \">= 3.0\"\n", [])
    out, st = rusp(dir, "gems:check", "--fast", rubygems: true)
    assert st.success?, out
    assert_match(/ok\s+rainbow 3\.\d+\.\d+: \/\S+\/gems\/rainbow-3/, out)
  end

  # The slow one: a real Spinel build of a single-file app with a fixture
  # gem (required by the generated manifest: Bundler.require's job), its
  # dependency (required by the app: resolved through -I), and a gem of the
  # :test group that the release build leaves out (evilgem would be refused);
  # then the same build with development and test groups added, which must
  # give the same bytes.
  def test_build_compiles_a_pure_ruby_gem_into_the_binary
    need_spinel
    dir = app("build", "gem \"shouty\", \"~> 1.0\"\ngem \"rusp_hello\"\n\ngroup :test do\n  gem \"evilgem\"\nend\n", %w[shouty-1.2.0 tinydep-0.3.0 evilgem-0.1.0])
    File.write(File.join(dir, "app.rb"), <<~RUBY)
      require_relative #{File.join(ROOT, "lib/rusp").dump}
      require "tinydep"

      puts Shouty.shout("gems work")
      puts Tinydep.bang("dependency") + " " + Shouty::VERSION
      puts Rusp::Hello.greeting("Ada")

      class PagesController < Rusp::Controller
        def index
          render plain: Shouty.whisper("HELLO")
        end
      end

      Rusp.routes do
        root "pages#index"
      end

      Rusp.run
    RUBY
    out, st = rusp(dir, "build", "app.rb", "-o", "build/app")
    assert st.success?, out
    assert_match "gems  shouty 1.2.0, rusp_hello 0.1.0, tinydep 0.3.0", out
    refute_match "telemetry  time per gem", out # a release build without telemetry: no wrappers
    refute_match "evilgem", out
    out, st = Open3.capture2e(File.join(dir, "build/app"), "routes", chdir: dir)
    assert st.success?, out
    assert_match "GEMS WORK!\ndependency! 1.2.0\nHello, Ada! (rusp_hello 0.1.0, ", out
    assert_match "pages#index", out
    # development and test groups are not part of a release build at all:
    # a gem that is not installed, a refused C extension and the dev tools
    # change nothing, byte for byte
    first = File.binread(File.join(dir, "build/app"))
    File.write(File.join(dir, "Gemfile"), File.read(File.join(dir, "Gemfile")) + <<~GEMFILE)
      group :development do
        gem "rusp_linter"
        gem "rusp_console"
        gem "rusp_lsp"
        gem "no_such_gem"
      end
      gem "bcrypt", group: :test
      group :development, :test do
        gem "debugtool", "~> 9.0"
      end
    GEMFILE
    out, st = rusp(dir, "build", "app.rb", "-o", "build/app")
    assert st.success?, out
    refute_match(/no_such_gem|bcrypt|rusp_linter/, out)
    assert first == File.binread(File.join(dir, "build/app")), "the release binary changed with the development and test groups"
  end

  # A full app (rusp new) with telemetry on: `rusp build --report` prints
  # the code size per gem; the server then attributes request time to the
  # gems (rusp.gem.duration, by gem and route) in GET /rusp/metrics.
  def test_full_app_size_report_and_time_per_gem
    need_spinel
    work = File.join(WORK, "full")
    FileUtils.rm_rf(work)
    FileUtils.mkdir_p(work)
    out, st = rusp(work, "new", "tmshop")
    assert st.success?, out
    dir = File.join(work, "tmshop")
    FileUtils.mkdir_p(File.join(dir, "vendor/gems"))
    %w[shouty-1.2.0 tinydep-0.3.0].each { |f| FileUtils.cp_r(File.join(FIXTURES, f), File.join(dir, "vendor/gems")) }
    File.write(File.join(dir, "Gemfile"), "gem \"shouty\"\ngem \"rusp_hello\"\n")
    File.write(File.join(dir, "config/telemetry.rb"), "Rusp.telemetry do\n  enabled true\n  prometheus true\nend\n")
    File.write(File.join(dir, "app/controllers/gems_controller.rb"),
               "class GemsController < ApplicationController\n  def index\n" \
               "    render plain: Shouty.shout(\"hi\") + \" \" + Rusp::Hello::Greeter.new(\"!\").greet(\"Ada\")\n  end\nend\n")
    File.write(File.join(dir, "config/routes.rb"), "Rusp.routes do\n  get \"/gems\", to: \"gems#index\"\nend\n")
    out, st = rusp(dir, "build", "--report")
    assert st.success?, out
    assert_match(/telemetry  time per gem: \d+ class(es)? of shouty, .*rusp_hello/, out)
    assert_match "size report for bin/tmshop", out
    assert_match(/Rusp \(lib\/\)\s+[\d.]+ (KB|MB)/, out)
    assert_match(/gem shouty 1\.2\.0\s+\d/, out)
    assert_match(/integration hello \(gem rusp_hello\)\s+\d/, out)
    assert_match(/code total\s+[\d.]+ MB/, out)
    port = 9561
    log = File.join(work, "server.log")
    pid = Process.spawn({ "PORT" => port.to_s, "RUSP_WORKERS" => "1", "RUSP_ELASTIC" => "0", "RUSP_ENV" => "production",
                          "SECRET_KEY_BASE" => "s" * 64 }, [File.join(dir, "bin/tmshop"), "tmshop"], out: log, err: log, chdir: dir)
    begin
      ready = false
      200.times do
        begin
          TCPSocket.new("127.0.0.1", port).close
          ready = true
          break
        rescue SystemCallError
          sleep 0.05
        end
      end
      assert ready, File.read(log)
      2.times do
        res = Net::HTTP.get_response(URI("http://127.0.0.1:#{port}/gems"))
        assert_equal "HI! Hello, Ada!", res.body
      end
      body = Net::HTTP.get(URI("http://127.0.0.1:#{port}/rusp/metrics"))
      assert_match(/rusp_gem_duration_count\{gem="shouty",route="GET \/gems"\} 2/, body)
      assert_match(/rusp_gem_duration_count\{gem="rusp_hello",route="GET \/gems"\} 2/, body)
    ensure
      Process.kill("TERM", pid) rescue nil
      Process.wait(pid) rescue nil
    end
  end
end
