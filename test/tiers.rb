# frozen_string_literal: true

# Which tier runs which suite (script/test; docs/testing.md, "Tiers").
#
#   static  never calls Spinel or Fluxpinel: source rules, docs, lint, the
#           CLI with stand-in toolchains, JavaScript under node
#   flux    runs on Fluxpinel, Spinel's interpreter: no binary is compiled
#   dev     the development server and commands on Fluxpinel (rusp server,
#           the checks, the footprint, the generators and db: tasks):
#           nothing compiled, but minutes each, so in full only
#   smoke   compiled apps that prove the behaviour the flux suites check
#           also compiles; quick runs them only from cached builds
#   full    every other compiled suite
#
# quick = static + flux + smoke (cached builds only)
# full  = every suite: all five tiers, the example builds run_all.sh did,
#         the fuzzers. A behaviour suite that moved to Fluxpinel runs there;
#         views and http also run compiled as smoke apps (the same
#         assertions, proving they compile), the unit tests compiled in full
#         (their C-path tests run only compiled).
#
# A suite is an entry: its command (run from the checkout's root) and, for
# a suite that runs a prebuilt binary, the builds it needs first (`needs`:
# each [directory, rusp build arguments...]).
module RuspTiers
  # The example apps run_all.sh built before the suites that take a binary.
  EXAMPLES = {
    "blog" => ["examples/blog/app.rb", "-o", "build/blog"],
    "notes" => ["examples/notes"],
    "chat" => ["examples/chat"],
    "ops" => ["examples/ops"]
  }.freeze

  # env: settings of the suite's own (nil unsets one the runner sets)
  # engines: %w[flux compiled] for a suite that runs either way; its
  # compiled run is in the tier `compiled` names (:smoke or :full).
  def self.feature(name, tier, needs: [], args: [], engines: nil, compiled: nil, env: {})
    path = ["test/#{name}_test.rb", "test/#{name}_feature_test.rb"].find { |f| File.exist?(File.join(ROOT, f)) } || "test/#{name}_test.rb"
    { name: name, tier: tier, cmd: ["ruby", "-Itest", path] + args, needs: needs, engines: engines, compiled: compiled, env: env }
  end

  # Suites that check what a new app's credentials are made of: fresh ones.
  FRESH_CREDENTIALS = { "RUSP_NEW_CREDENTIALS" => nil }.freeze
  # Suites that measure the binary (its size, CPU time, memory, stack
  # depth, timing): built at Spinel's own -O level, as a release build is.
  RELEASE_OPT = { "RUSP_TEST_OPT" => nil }.freeze
  # A suite that edits sources while Spinel compiles them: no cache.
  NO_CACHE = { "RUSP_TEST_BUILD_CACHE" => "0" }.freeze

  ROOT = File.expand_path("..", __dir__)

  SUITES = [
    # ---- static
    feature("framework_rules", :static),
    feature("docs", :static),
    feature("lint", :static),
    feature("live_client", :static),
    feature("installer", :static),
    feature("launcher", :static),
    feature("live_track", :static),
    feature("jbuilder", :static),
    feature("ports", :static),
    # ---- flux (Fluxpinel: no compile)
    feature("unit_framework", :flux, engines: %w[flux compiled], compiled: :full),
    feature("minitest_compat", :flux),
    feature("compat", :flux),
    feature("rails_commands", :dev, env: FRESH_CREDENTIALS),
    feature("dev_footprint", :dev, env: RELEASE_OPT),
    feature("devloop", :dev),
    feature("dev_checks", :dev),
    feature("dev_boot", :dev),
    feature("preload", :dev),
    feature("rails_code", :flux),
    feature("views", :flux, engines: %w[flux compiled], compiled: :smoke),
    feature("record", :flux, engines: %w[flux]),
    feature("admin", :flux, engines: %w[flux]),
    feature("platform", :flux, engines: %w[flux]),
    feature("services", :flux, engines: %w[flux]),
    feature("multidb", :flux, engines: %w[flux]),
    feature("http", :flux, engines: %w[flux compiled], compiled: :smoke),
    feature("storage_services", :flux, engines: %w[flux]),
    feature("request_log", :flux, engines: %w[flux]),
    feature("active_record_parity", :flux, engines: %w[flux]),
    # ---- smoke (compiled; cached builds in quick)
    feature("integration", :smoke, needs: %w[blog], args: ["build/blog"]),
    # ---- full (compiled)
    feature("api_cable", :full, needs: %w[chat], args: ["examples/chat/bin/chat"]),
    feature("auth", :full),
    feature("check", :full),
    feature("cli", :full, env: FRESH_CREDENTIALS),
    feature("convert", :full),
    feature("convert_devise", :full),
    feature("log_json_build", :full),
    feature("tailwind", :full),
    feature("coroutine", :full, env: RELEASE_OPT),
    feature("credentials", :full, env: FRESH_CREDENTIALS),
    feature("database_adapters", :full),
    feature("elastic", :full),
    feature("embed_snapshot", :full, env: NO_CACHE),
    feature("environments", :full),
    feature("frontend", :full),
    feature("fullstack", :full, needs: %w[notes], args: ["examples/notes/bin/notes"]),
    feature("gc_due", :full, env: RELEASE_OPT),
    feature("gem_install", :full),
    feature("gems", :full, env: RELEASE_OPT),
    feature("gzip", :full),
    feature("integrations", :full, env: RELEASE_OPT),
    feature("layout", :full),
    feature("lean_master", :full, needs: %w[notes], env: RELEASE_OPT),
    feature("listener", :full, needs: %w[ops]),
    feature("lsp", :full),
    feature("modules", :full, env: RELEASE_OPT),
    feature("offline", :full),
    feature("on_demand", :full, needs: %w[ops]),
    feature("ops", :full, needs: %w[notes]),
    feature("park", :full),
    feature("preempt", :full, env: RELEASE_OPT),
    feature("rack", :full, env: RELEASE_OPT),
    feature("rails_parity", :full),
    feature("runtime_names", :full),
    feature("security", :full, env: RELEASE_OPT),
    feature("site", :full),
    feature("shared_connections", :full, needs: %w[ops]),
    feature("solo_database", :full, env: RELEASE_OPT),
    feature("solo_jobs", :full, env: RELEASE_OPT),
    feature("spinel_fork", :full),
    # (the Spinel checkouts spinel:install builds, kept between runs: minutes each)
    feature("spinel_lock", :full, env: { "RUSP_TEST_SPINEL_CACHE" => File.join(ROOT, "tmp/test-spinels") }),
    feature("supervision", :full, env: RELEASE_OPT),
    feature("telemetry", :full, needs: %w[ops]),
    feature("threads", :full, env: RELEASE_OPT),
    feature("tls", :full),
    feature("tls_server", :full),
    feature("typing", :full),
    feature("upgrade", :full),
    feature("welcome", :full),
    feature("ws_placement", :full),
    { name: "notes_app_tests", tier: :dev, cmd: ["sh", "-c", "cd examples/notes && ../../bin/rusp test"], needs: [] },
    { name: "fuzz_http", tier: :full, cmd: ["ruby", "test/fuzz/fuzz.rb", "examples/chat/bin/chat"], needs: %w[chat] },
    { name: "fuzz_parsers", tier: :full, cmd: ["ruby", "test/fuzz/parsers.rb"], needs: [] },
    { name: "fuzz_image", tier: :full, cmd: ["ruby", "test/fuzz/image.rb"], needs: [] },
    { name: "fuzz_native", tier: :full, cmd: ["ruby", "test/fuzz/native.rb"], needs: [] }
  ] + Dir.glob(File.join(ROOT, "{lib/rusp/integrations/*/test,gems/*/test}/*_feature_test.rb")).sort.map do |f|
    rel = f.delete_prefix(ROOT + "/")
    { name: File.basename(f, "_feature_test.rb") + "_gem", tier: :full, cmd: ["ruby", rel], needs: [] }
  end

  # A suite file no entry above names runs in full, so a new suite is never
  # left out (give it an entry to place it in another tier).
  named = SUITES.flat_map { |s| s[:cmd] }
  (Dir.glob(File.join(ROOT, "test/*_test.rb")) + Dir.glob(File.join(ROOT, "{lib/rusp/integrations/*/test,gems/*/test}/*_feature_test.rb"))).sort.each do |f|
    rel = f.delete_prefix(ROOT + "/")
    next if named.include?(rel)

    SUITES << { name: File.basename(f, ".rb").sub(/(_feature)?_test\z/, ""), tier: :full, cmd: ["ruby", "-Itest", rel], needs: [], env: {} }
  end

  # Files a suite covers beyond what its own file names (touched).
  COVERS = {
    "unit_framework" => %w[test/unit/** lib/rusp/integrations/*/test/unit/**],
    "devloop" => %w[cli/devloop.rb lib/rusp/server/dev_*.rb],
    "dev_boot" => %w[cli/devloop.rb cli/iseq_cache.rb],
    "dev_checks" => %w[cli/check.rb gems/rusp_lsp/lsp/checks.rb],
    "ports" => %w[test/support/ports.rb],
    "framework_rules" => %w[test/framework_comparison_allowlist.txt],
    "notes_app_tests" => %w[examples/notes/**]
  }.freeze

  # The suites a change touches: a suite whose own file changed; one whose
  # file names a changed file (suites name what they cover: cli/devloop,
  # lib/rusp/server/dev_loop, examples/ui, fixtures/threads...); one whose
  # COVERS match. script/gate runs them beside the quick tier.
  #: (Array[String]) -> Array[String]
  def self.touched(paths)
    texts = SUITES.to_h do |s|
      f = s[:cmd].find { |c| c.end_with?(".rb") }
      [s[:name], f && File.exist?(File.join(ROOT, f)) ? File.read(File.join(ROOT, f), encoding: "UTF-8").scrub : ""]
    end
    out = []
    paths.each do |p|
      SUITES.each do |s|
        name = s[:name]
        own = s[:cmd].include?(p)
        covered = COVERS.fetch(name, []).any? { |g| File.fnmatch?(g, p, File::FNM_PATHNAME | File::FNM_EXTGLOB) }
        out << name if own || covered || mentions?(texts[name], p)
      end
    end
    out.uniq
  end

  # Does a suite's text name the changed file? By the path that reads as
  # one thing: examples/APP and test/fixtures/NAME as a whole; a file under
  # cli/, lib/ or gems/ by its path without .rb, as a whole word
  # ("lib/rusp/view/live" is not "lib/rusp/view/live_diff").
  def self.mentions?(text, path)
    key = if (m = path.match(%r{\A(examples/[^/]+)/})) then m[1]
          elsif (m = path.match(%r{\Atest/fixtures/([^/]+)/})) then "fixtures/#{m[1]}"
          elsif path.match?(%r{\A(cli|lib|gems)/.+\.rb\z}) then path.delete_suffix(".rb")
          end
    return false if key.nil? || key == "lib/rusp" # (the framework itself: every suite loads it)

    text.match?(/(?<![\w\/])#{Regexp.escape(key)}(?![\w\/])/)
  end

  def self.quick = SUITES.select { |s| %i[static flux smoke].include?(s[:tier]) }
  def self.full = SUITES
  def self.find(name) = SUITES.find { |s| s[:name] == name || s[:cmd].include?(name) || s[:name] == File.basename(name.to_s, ".rb").sub(/(_feature)?_test\z/, "") }
end
