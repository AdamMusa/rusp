# What the rusp command downloads or builds, and when: only `rusp check
# --fix` (and `--fix --all`) installs anything, each piece checked against
# the toolchain.json of the installed gem (installer/toolchain.json; a
# clone's lists no assets, so a clone downloads nothing and uses the Spinel
# cli/build.sh found).
#
#   Spinel with Fluxpinel   what build, server, console, test, runner,
#                           routes and db:... compile or run the app with
#   Rusp's C for Fluxpinel  the framework's C compiled once for that
#                           interpreter (FLUXPINEL_CACHE, cli/rusp.rb)
#   SQLite (prebuilt)       an app whose config/database.yml names a SQLite
#                           database (the default); an app on PostgreSQL or
#                           MySQL only gets Rusp's stand-in instead
#                           (vendor/sqlite/stub.c, compiled)
#   the SQLite source       only where no prebuilt SQLite fits this machine
#   rusp-lsp (prebuilt)     the editor's language server, for an app whose
#                           Gemfile has rusp_lsp (never compiled on a
#                           user's machine: a clone compiles it)
#   rusp_pg / rusp_mysql    the adapter gem the app's database needs, from
#                           RubyGems, when it is not installed yet
#
# Every other command -- new, generate, build, server, console, routes,
# test, db:... -- downloads and builds none of these: a missing piece stops
# it at once with one line, "Spinel 49eda357 is not installed: run `rusp
# check --fix`" (toolchain_missing!), before any work. `rusp check --fix`
# installs everything the app in the current directory needs; outside an
# app, everything a new app needs (Spinel with Fluxpinel, SQLite, Rusp's C
# for Fluxpinel, the language server), so after `gem install rusp` and one
# `rusp check --fix`, `rusp new demo` and `rusp server` just work. `rusp
# check --fix --all` every piece and adapter gem (CI images, offline use).
module RuspCLI
  # The installer (installer/rusp_installer.rb beside the framework).
  #: () -> untyped
  def self.toolchain_installer
    require File.join(RUSP_HOME, "installer/rusp_installer")
    RuspInstaller
  end

  # The gem's record of its release assets, nil when it lists none (a clone).
  def self.toolchain
    return $rusp_toolchain unless $rusp_toolchain.nil?
    path = File.join(RUSP_HOME, "installer/toolchain.json")
    $rusp_toolchain = false
    if File.exist?(path)
      tc = toolchain_installer::Toolchain.new(path)
      $rusp_toolchain = tc unless (tc.data["assets"] || {}).empty?
    end
    $rusp_toolchain
  end
  $rusp_toolchain = nil

  # --from DIR of `rusp check --fix` (the assets read from a directory).
  $rusp_toolchain_from = ""

  # Whether a download may happen here: RUSP_NO_DOWNLOAD=1 refuses every one.
  def self.toolchain_offline?
    ENV["RUSP_NO_DOWNLOAD"].to_s == "1"
  end

  # True only while `rusp check --fix` installs (check_fix), and in the
  # command it runs to compile Rusp's C for Fluxpinel (RUSP_TOOLCHAIN_FIX=1,
  # fluxpinel_warm): no other command downloads, builds Spinel, compiles
  # Rusp's C for Fluxpinel or builds SQLite.
  $rusp_toolchain_fixing = ENV["RUSP_TOOLCHAIN_FIX"].to_s == "1"

  # A piece of the toolchain is missing outside `rusp check --fix`: one
  # line saying what, and the command stops (exit 1) before any work.
  #: (String) -> void
  def self.toolchain_missing!(what)
    die("#{what} is not installed: run `rusp check --fix`")
  end

  # Spinel and Fluxpinel for `why` (the command that needs them): the
  # revision the app's rusp.lock pins (outside an app, the one this Rusp is
  # verified with), in ~/.cache/rusp/spinel/<rev>/. Outside `rusp check
  # --fix` a missing one stops the command (toolchain_missing!); --fix
  # downloads it, or builds it from source on a platform with no Spinel
  # asset (asked first on a terminal). SPINEL, when set, wins and nothing
  # is installed.
  #: (String) -> void
  def self.need_spinel(why)
    return unless ENV["SPINEL"].to_s.empty?
    rev = lock_spinel(".")
    rev = pinned_spinel if rev.empty?
    return if rev.empty?
    have = spinel_cached(rev)
    return if !have.empty? && File.exist?(exe(File.join(File.dirname(have), "bin/fluxpinel")))
    tc = toolchain
    return unless tc # a clone: the Spinel cli/build.sh found
    unless $rusp_toolchain_fixing
      toolchain_missing!("Spinel #{rev[0, 8]}") if have.empty?
      return # (no Fluxpinel beside it: the command that runs the app says so, dev_runner)
    end
    setup = toolchain_installer::Setup
    full, asset = tc.spinel_asset(rev, toolchain_installer.platform)
    if asset && have.empty? && !$rusp_build_spinel
      die("Spinel #{rev[0, 12]} is not installed, and RUSP_NO_DOWNLOAD=1 refuses the download (#{why} needs it)") if toolchain_offline?
      loop do
        begin
          setup.spinel!(tc, rev, spinel_cache_root, "#{why} needs it (once per Spinel revision)", RUSP_VERSION,
                        from: $rusp_toolchain_from, repo: pinned_spinel_repo)
          break
        rescue RuspInstaller::Error => e
          next if setup.download_failed("Spinel #{full[0, 12]}", e.message) == :retry
          toolchain_build_spinel(rev)
          break
        end
      end
      toolchain_spinel_loads(rev)
    elsif have.empty? && $rusp_build_spinel
      toolchain_build_spinel(rev) # rusp check --fix --build-spinel
    elsif have.empty? && toolchain_move_instead?(tc, rev, why)
      return need_spinel(why) # (moved: the gem's pinned Spinel now, downloaded)
    elsif have.empty?
      unless $stdin.tty? && $stdout.tty?
        die("Spinel #{rev[0, 12]} is not installed, and there is no prebuilt one for this machine " \
            "(#{toolchain_installer.platform.empty? ? RUBY_PLATFORM : toolchain_installer.platform}).\n" \
            "  `rusp check --fix` builds it from source (#{setup::SOURCE_BUILD}); #{why} needs it.")
      end
      print "#{why} needs Spinel #{rev[0, 12]}, which has no prebuilt build for this machine. " \
            "Build it from source now (#{setup::SOURCE_BUILD})? [Y/n] "
      $stdout.flush
      a = $stdin.gets.to_s.strip.downcase
      exit(1) unless a.empty? || a.start_with?("y")
      toolchain_build_spinel(rev)
    end
    $rusp_spinel = "" # chosen again: the one just installed
  end

  # The app's rusp.lock pins a Spinel this gem has no prebuilt build of (an
  # app made with an older Rusp that is not installed), while the gem's own
  # pin has one: moving the app to this version (`rusp upgrade`, which edits
  # rusp.lock and the Gemfile) beats a ten-minute source build. `rusp check
  # --fix` moves it; on a terminal the command asks; elsewhere it says how.
  # Answers whether the app was moved.
  #: (untyped, String, String) -> bool
  def self.toolchain_move_instead?(tc, rev, why)
    pin = pinned_spinel
    return false if pin.empty? || spinel_matches?(rev, pin) || !File.exist?("config/routes.rb")
    _f, asset = tc.spinel_asset(pin, toolchain_installer.platform)
    return false unless asset
    app_v = File.exist?(LOCK_FILE) ? File.read(LOCK_FILE)[/^rusp\s+(\S+)\s*$/, 1].to_s : ""
    say "This app is locked to Spinel #{rev[0, 12]}#{app_v.empty? ? "" : " (Rusp #{app_v})"}, which has no prebuilt build for this machine; " \
        "Rusp #{RUSP_VERSION} is verified with Spinel #{pin[0, 12]}, which has one (#{toolchain_installer.size_text(asset["size"].to_i)})."
    move = $rusp_cli_cmd == "check" || $rusp_cli_cmd == "doctor"
    if !move && $stdin.tty? && $stdout.tty?
      print "#{paint("[m]", "bold")}ove the app to Rusp #{RUSP_VERSION} / #{paint("[b]", "bold")}uild Spinel #{rev[0, 12]} from source " \
            "(#{toolchain_installer::Setup::SOURCE_BUILD}) / #{paint("[q]", "bold")}uit [M/b/q] "
      $stdout.flush
      a = $stdin.gets.to_s.strip.downcase
      exit(1) if a.start_with?("q")
      return false if a.start_with?("b")
      move = true
    end
    unless move
      die("#{why} needs Spinel #{rev[0, 12]}: `rusp upgrade #{RUSP_VERSION}` moves the app to this version (or `rusp check --fix` does), " \
          "`rusp check --fix --build-spinel` builds the old one from source")
    end
    die("could not move the app to Rusp #{RUSP_VERSION} (above)") unless system(*self_command, "upgrade", RUSP_VERSION)
    $rusp_spinel = ""
    true
  end

  # Spinel `rev` built from source into the cache, with the staged progress.
  #: (String) -> void
  def self.toolchain_build_spinel(rev)
    setup = toolchain_installer::Setup
    setup.build_spinel_staged(rev, File.join(RUSP_HOME, "cli/spinel_install.sh"), spinel_cache_root, spinel_repo, wanted_spinel_repo)
    setup.item "ok", "Spinel #{rev[0, 12]} with Fluxpinel: built from source in #{spinel_cache_root}"
  end
  $rusp_build_spinel = false

  # Each program of a downloaded Spinel run once: does it load here? (A
  # missing system library is named with the package that provides it.)
  #: (String) -> void
  def self.toolchain_spinel_loads(rev)
    bin = spinel_cached(rev)
    return if bin.empty?
    dir = File.dirname(bin)
    why = RuspLoad.problem(exe(File.join(dir, "bin/spinel")))
    die("Spinel #{rev[0, 12]} does not start on this machine:\n  " + why.gsub("\n", "\n  ")) unless why.empty?
    why = RuspLoad.problem(exe(File.join(dir, "bin/fluxpinel")))
    check_item("fail", "Fluxpinel does not start on this machine (rusp server and rusp console need it): #{why.lines.first.to_s.strip}",
               "", why.lines.last.to_s.strip) unless why.empty?
  end

  # Does the app here use SQLite? Its config/database.yml names a SQLite
  # database (or it has models and no such file), or RUSP_DB_ADAPTERS does.
  #: () -> bool
  def self.app_uses_sqlite?
    return true if ENV["RUSP_DB_ADAPTERS"].to_s.split(",").any? { |a| db_adapter_family(a.strip) == "sqlite3" && !a.strip.empty? }
    fams = gems_adapter_families(Dir.pwd)
    fams.empty? || fams.include?("sqlite3")
  end

  # SQLite's libraries in sqlite_dir for `why`: the prebuilt release asset
  # when the gem lists one for this machine (no compile); else compiled
  # from vendor/sqlite (its source downloaded first when the gem has none).
  # Outside `rusp check --fix` a missing one stops the command
  # (toolchain_missing!). Answers false when it cannot be had (said why).
  #: (String) -> bool
  def self.need_sqlite(why)
    return true if File.exist?(File.join(sqlite_dir, "librusp_sqlite3.a")) # (before the installer is loaded: a third of a second)
    src = File.join(RUSP_HOME, "vendor/sqlite/sqlite3.c")
    tc = toolchain
    return true unless tc
    toolchain_missing!("SQLite") unless $rusp_toolchain_fixing
    setup = toolchain_installer::Setup
    begin
      key, asset = tc.sqlite(toolchain_installer.platform)
      if asset && !toolchain_offline? && (!File.exist?(src) || toolchain_installer.sqlite_key(RUSP_HOME) == key)
        return true if setup.sqlite!(tc, sqlite_dir, why, RUSP_VERSION, from: $rusp_toolchain_from)
      end
      return true if File.exist?(src)
      if toolchain_offline?
        error_msg "SQLite is not installed, and RUSP_NO_DOWNLOAD=1 refuses the download (#{why})"
        return false
      end
      return true if setup.sqlite_source!(tc, File.dirname(src), "no prebuilt SQLite fits this machine; it is compiled once (#{why})",
                                          RUSP_VERSION, from: $rusp_toolchain_from)
      error_msg "no prebuilt SQLite for this machine, and the gem lists no SQLite source to compile"
      false
    rescue RuspInstaller::Error, SystemCallError => e
      error_msg "could not download SQLite: #{e.message}\n#{setup.fix_hint(e.message)}"
      false
    end
  end

  # The adapter gems a family needs (config/database.yml's adapter).
  ADAPTER_GEM_FOR = [["postgresql", "rusp_pg", "PostgreSQL"], ["mysql2", "rusp_mysql", "MySQL"]]

  # Is first-party gem `name` at Rusp's version where the build finds it
  # (RUSP_HOME/gems, the app's vendor/gems, RubyGems)?
  #: (String) -> bool
  def self.first_party_gem_present?(name)
    return true if File.exist?(File.join(RUSP_HOME, "gems", name, "integration.rusp"))
    return true if File.exist?(File.join(Dir.pwd, "vendor/gems", name, "integration.rusp"))
    gems_rubygems_dirs.any? { |d| File.exist?(File.join(d, "gems", "#{name}-#{RUSP_VERSION}", "integration.rusp")) }
  end

  # The adapter gem of each database family the app uses (or `families`),
  # installed from RubyGems at Rusp's version when it is not there yet:
  # one line each, what and why. Answers false when an install failed.
  #: (Array[String], String) -> bool
  def self.need_adapter_gems(families, whose = "the app's")
    ok = true
    ADAPTER_GEM_FOR.each do |fam, gem, label|
      next unless families.include?(fam)
      next if first_party_gem_present?(gem)
      ok = false unless install_first_party_gem(gem, "#{whose} database is #{label}")
    end
    ok
  end

  # Every command but `rusp check --fix`: the adapter gem of each database
  # family the app uses must be there already; a missing one stops the
  # command with Bundler's advice, and nothing is installed
  # (an install on the way to a db:migrate made it slow and surprising).
  # A few File.exist? calls: no gem specification is read.
  #: (Array[String], String) -> void
  def self.require_adapter_gems(families, whose = "the app's")
    ADAPTER_GEM_FOR.each do |fam, gem, label|
      next unless families.include?(fam)
      next if first_party_gem_present?(gem)
      die(missing_gem_message(gem, "#{whose} database is #{label}"))
    end
  end

  # Bundler's words for a gem that is not installed, and what to run.
  #: (String, String) -> String
  def self.missing_gem_message(gem, why)
    "Could not find gem '#{gem} (= #{RUSP_VERSION})' in locally installed gems (#{why}).\n" \
      "Run `bundle install` in #{Dir.pwd} to install missing gems, or `rusp check --fix`, which installs what the app needs."
  end

  # Can gems be installed into `dir` (it, or the first of its parents that
  # exists, is writable)?
  #: (String) -> bool
  def self.gem_dir_writable?(dir)
    d = dir
    d = File.dirname(d) until File.exist?(d) || File.dirname(d) == d
    File.writable?(d)
  end

  # The release's NAME-VERSION.gem in a directory the assets come from
  # (`rusp check --fix --from DIR`, RUSP_TOOLCHAIN_URL=file:///dir: offline
  # installs, and the release's own install test before the gems are
  # published), "" when there is none: then RubyGems.
  #: (String) -> String
  def self.local_gem_file(name)
    dirs = [$rusp_toolchain_from]
    url = ENV["RUSP_TOOLCHAIN_URL"].to_s
    dirs << url.delete_prefix("file://").gsub("{version}", RUSP_VERSION) if url.start_with?("file://")
    dirs.each do |d|
      next if d.to_s.empty?
      f = File.join(d, "#{name}-#{RUSP_VERSION}.gem")
      return f if File.file?(f)
    end
    ""
  end

  # `gem install NAME -v RUSP_VERSION`, through this Ruby's RubyGems (into
  # the user's gem directory when the default one is not writable).
  #: (String, String) -> bool
  def self.install_first_party_gem(name, why)
    if toolchain_offline?
      error_msg "#{name} #{RUSP_VERSION} is not installed, and RUSP_NO_DOWNLOAD=1 refuses the download (#{why}): gem install #{name} -v #{RUSP_VERSION}"
      return false
    end
    setup = toolchain_installer::Setup
    t0 = setup.now
    local = local_gem_file(name)
    say "#{paint("Installing", "bold")} #{name} #{RUSP_VERSION} from #{local.empty? ? "RubyGems" : rel_path(local)}: #{why}"
    begin
      require "rubygems/dependency_installer"
      user = !gem_dir_writable?(Gem.dir)
      inst = Gem::DependencyInstaller.new(user_install: user, document: [], prerelease: Gem::Version.new(RUSP_VERSION).prerelease?,
                                          domain: local.empty? ? :both : :local)
      inst.install(local.empty? ? name : local, Gem::Requirement.new("= #{RUSP_VERSION}"))
      spec = inst.installed_gems.find { |s| s.name == name }
      Gem::Specification.reset
      $rusp_cli_gem_rubygems_read = false # read again: the new gem's directory
      $rusp_cli_gem_rubygems = [""].first(0)
      size = spec && File.exist?(spec.cache_file) ? "#{toolchain_installer.size_text(File.size(spec.cache_file))} in " : ""
      check_item("ok", "#{name} #{RUSP_VERSION}: installed#{user ? " in #{Gem.user_dir}" : ""} (#{size}#{(setup.now - t0).round(1)}s)", "", "")
      true
    rescue Gem::Exception, SystemCallError, SocketError => e
      error_msg "could not install #{name} #{RUSP_VERSION}: #{e.message.lines.first.to_s.strip}\n" \
                "Install it yourself (gem install #{name} -v #{RUSP_VERSION}), then run the command again."
      false
    end
  end

  # The database families the app here uses: config/database.yml's (or
  # SQLite for an app with models and no such file) and its Gemfile's
  # adapter gems (rusp_sqlite, rusp_pg, rusp_mysql).
  #: () -> Array[String]
  def self.app_db_families
    fams = gems_adapter_families(Dir.pwd)
    names = gems_gemfile_names(Dir.pwd)
    [["rusp_sqlite", "sqlite3"], ["rusp_pg", "postgresql"], ["rusp_mysql", "mysql2"]].each do |g, f|
      fams << f if names.include?(g) && !fams.include?(f)
    end
    fams
  end

  # What a database family downloads the first time: SQLite's libraries,
  # or the adapter gem.
  #: (Array[String], String) -> bool
  def self.need_database(fams, why)
    ok = true
    ok = need_sqlite(why) && ok if fams.include?("sqlite3")
    need_adapter_gems(fams, "the app's") && ok
  end

  # `rusp check --fix [--all]`'s downloads, before its checks: in an app,
  # what the app needs (Spinel, then SQLite or its adapter gems, and the
  # language server when its Gemfile has rusp_lsp); outside one, what a new
  # app needs: Spinel, SQLite and the language server (an adapter gem is
  # installed by `rusp check --fix` in the PostgreSQL or MySQL app); with
  # all, every piece and adapter gem.
  #: (bool) -> void
  def self.toolchain_fix(all)
    in_app = File.exist?("config/routes.rb")
    need_spinel(all ? "rusp check --fix --all" : "rusp check --fix")
    fams = all ? ["sqlite3", "postgresql", "mysql2"] : (in_app ? app_db_families : ["sqlite3"])
    why = if all
            "rusp check --fix --all"
          elsif in_app
            "the app's database is #{fams.map { |f| { "sqlite3" => "SQLite", "postgresql" => "PostgreSQL", "mysql2" => "MySQL" }[f] }.join(" and ")}"
          else
            "a new app's database is SQLite (the default)"
          end
    die("could not install what the app's database needs (see above)") unless need_database(fams, why)
  end

  # The language server, last of the downloads (Rusp's C for Fluxpinel
  # compiles meanwhile, outside an app): in an app whose Gemfile has
  # rusp_lsp, outside one, and with all.
  #: (bool) -> void
  def self.toolchain_fix_lsp(all)
    in_app = File.exist?("config/routes.rb")
    return unless toolchain && (all || !in_app || gems_gemfile_names(Dir.pwd).include?("rusp_lsp"))
    need_lsp(all ? "rusp check --fix --all" : (in_app ? "the Gemfile's rusp_lsp (the editor's language server)" : "rusp check --fix"))
  end

  # `rusp check --fix`: Rusp's C compiled for Fluxpinel now, once per Rusp
  # and Spinel version, so that no other command compiles it. The
  # interpreter compiles the framework's C fragments as the program that
  # holds them loads; the objects are named by their C, so the cache is the
  # interpreter's and Rusp's, not an app's. Each program the development
  # commands run is loaded once, one after the other so that the objects
  # they share compile once (the budget is CPU time): the app's (`rusp
  # routes`: the web side, the models, the database adapter; in the app, or
  # outside one in a new app written in a temporary directory) and the db:
  # tasks' (`rusp db:version` in that scratch app, on an empty database of
  # its own: loaded, nothing migrated). Each is a rusp command of its own,
  # so each program is written exactly as `rusp server` and `rusp
  # db:migrate` write it (about 0.15 s of CPU to load the command).
  #
  # fluxpinel_warm_start forks a child that runs them in the background:
  # outside an app it starts as soon as
  # Spinel and SQLite are there, while the language server downloads and
  # the checks run; fluxpinel_warm_finish waits for it. Its failure is a
  # note, not a stop: the commands that run the app are not locked out (the
  # cache directory is made).
  $rusp_warm_pid = 0
  $rusp_warm_dir = ""
  $rusp_warm_scratch = ""
  $rusp_warm_log = ""

  #: () -> void
  def self.fluxpinel_warm_start
    return if $rusp_warm_pid != 0 || !ENV["FLUXPINEL_CACHE"].to_s.empty? || !Process.respond_to?(:fork)
    interp = dev_interpreter
    return if interp.empty? || !RuspLoad.problem(interp).empty?
    dir = fluxpinel_cache_dir(interp)
    return if Dir.exist?(dir)
    require "tmpdir"
    in_app = File.exist?("config/routes.rb")
    scratch = Dir.mktmpdir("rusp-warm")
    $rusp_warm_dir = dir
    $rusp_warm_scratch = scratch
    $rusp_warm_log = File.join(scratch, "warm.log")
    log = $rusp_warm_log
    $rusp_warm_pid = fork do
      begin
        $stdout.reopen(log, "w")
        $stderr.reopen($stdout)
        cli = self_command # (each program written by a rusp command of its own: as `rusp server` writes it)
        env = { "RUSP_TOOLCHAIN_FIX" => "1" }
        scratch_env = { "RUSP_TOOLCHAIN_FIX" => "1", "DATABASE_PATH" => File.join(scratch, "warm.sqlite3"), "DATABASE_URL" => nil }
        run = ->(e, dir, args) { Process.wait(Process.spawn(e, *cli, *args, chdir: dir, out: $stdout, err: $stdout)) }
        run.call(env, Dir.pwd, ["routes"]) if in_app
        # (an app on PostgreSQL or MySQL only: no scratch app on SQLite,
        # which would need SQLite for an app that does not use it)
        if !in_app || app_uses_sqlite?
          app = File.join(scratch, "warm")
          run.call(scratch_env, scratch, ["new", "warm"])
          if File.exist?(File.join(app, "config/routes.rb"))
            run.call(scratch_env, app, ["routes"]) unless in_app
            run.call(scratch_env, app, ["db:version"]) # (the db: tasks' program: loaded, its own empty database, nothing migrated)
          end
        end
        exit!(0)
      rescue SystemExit, StandardError => e
        $stderr.puts("warm: #{e.message}") unless e.is_a?(SystemExit)
        exit!(1)
      end
    end
  end

  # Waits for fluxpinel_warm_start's child, then says what it did.
  #: (Array[String]) -> void
  def self.fluxpinel_warm_finish(done)
    return if $rusp_warm_pid == 0
    pid = $rusp_warm_pid
    $rusp_warm_pid = 0
    t = Process.times
    with_spinner("Compiling Rusp's C for Fluxpinel, once per Rusp and Spinel version") { Process.wait(pid) }
    t2 = Process.times
    cpu = (t2.cutime + t2.cstime - t.cutime - t.cstime).round(2)
    dir = $rusp_warm_dir
    last = File.exist?($rusp_warm_log) ? File.read($rusp_warm_log).lines.map(&:strip).reject(&:empty?).last.to_s : ""
    FileUtils.cp($rusp_warm_log, File.join(RUSP_CACHE_DIR, "fluxpinel-warm.log")) if File.exist?($rusp_warm_log) # (what it printed, kept)
    FileUtils.rm_rf($rusp_warm_scratch) unless $rusp_warm_scratch.empty?
    if Dir.exist?(dir)
      done << "Fluxpinel: Rusp's C compiled (#{dir}; #{cpu} s of CPU)"
    else
      # (the app does not load yet: the directory is made anyway, so the
      # command that shows why is not stopped here; it compiles what it loads)
      FileUtils.mkdir_p(dir, mode: 0o700)
      done << "Fluxpinel: Rusp's C not compiled ahead (#{last.empty? ? "the app's program did not load" : last}); the next command that runs the app compiles it"
    end
  end

  # Both, one after the other (in an app: after the fixes that write its files).
  #: (Array[String]) -> void
  def self.fluxpinel_warm(done)
    fluxpinel_warm_start
    fluxpinel_warm_finish(done)
  end
end
