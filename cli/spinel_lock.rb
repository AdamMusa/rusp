# rusp.lock: the Spinel an app is built with.
#
#   # rusp.lock: the Spinel this app is built with. Commit it, like Gemfile.lock.
#   spinel 76523c459a8b15a454449bb0f5e19cba3f3333af
#   spinel_repo https://github.com/AdamMusa/spinel
#   rusp 0.1.0.alpha1
#   gem rainbow 3.1.1        (only when there is no Gemfile.lock)
#
# `rusp new` writes it from the Spinel in use; an app without one gets it
# at its first build. Every build (`rusp build`, `rusp server`, `rusp test`,
# `rusp console`, `rusp runner`, the db: tasks) checks the active Spinel
# against it and stops on a mismatch (RUSP_SPINEL_UNLOCKED=1 builds anyway,
# with a warning, and leaves the lock alone).
#
# The active Spinel: SPINEL when set; else the locked revision installed by
# `rusp spinel:install` (~/.cache/rusp/spinel/<rev>/spinel), or, outside an
# app (or before its lock exists), the revision of SPINEL_VERSION installed
# there; else the Spinel this command was compiled with.
#
# Gems: Gemfile.lock pins them when the app has one (not repeated here);
# otherwise the versions the build resolved are recorded as `gem` lines
# and pinned on later builds, the same way.
module RuspCLI
  LOCK_FILE = "rusp.lock"
  # The repository of a pin that names none: every Rusp is built on its fork
  # of Spinel (SPINEL_VERSION's second line names it for this Rusp).
  SPINEL_REPO = "https://github.com/AdamMusa/spinel"

  # ---- the lock file ---------------------------------------------------------------

  #: (String) -> String
  def self.lock_path(root)
    File.join(root, LOCK_FILE)
  end

  # The locked Spinel revision ("" without a lock).
  #: (String) -> String
  def self.lock_spinel(root)
    f = lock_path(root)
    return "" unless File.exist?(f)
    File.read(f).each_line do |l|
      m = l.strip.match(/\Aspinel\s+([0-9a-f]{7,40})\z/)
      return m[1].to_s if m
    end
    ""
  end

  # The locked Spinel repository: its spinel_repo line, or Rusp's fork for a
  # lock written before the line existed ("" without a lock).
  #: (String) -> String
  def self.lock_spinel_repo(root)
    f = lock_path(root)
    return "" unless File.exist?(f)
    File.read(f).each_line do |l|
      m = l.strip.match(/\Aspinel_repo\s+(\S+)\z/)
      return m[1].to_s if m
    end
    lock_spinel(root).empty? ? "" : SPINEL_REPO
  end

  # The repository the app's Spinel is taken from: its lock's, else SPINEL_VERSION's.
  #: () -> String
  def self.wanted_spinel_repo
    r = lock_spinel_repo(".")
    r.empty? ? pinned_spinel_repo : r
  end

  # Two repository URLs naming the same repository (".git", a trailing "/").
  #: (String, String) -> bool
  def self.same_repo?(a, b)
    repo_key(a) == repo_key(b)
  end

  #: (String) -> String
  def self.repo_key(u)
    u.strip.sub(%r{/+\z}, "").sub(/\.git\z/, "").downcase
  end

  # Where an installed Spinel came from: the .rusp-repository its install
  # wrote, else its checkout's git origin; "" when it cannot be told.
  #: (String) -> String
  def self.spinel_origin(bin)
    dir = File.dirname(bin)
    f = File.join(dir, ".rusp-repository")
    return File.read(f).strip if File.exist?(f)
    # an install from before the file existed: its clone's origin may be a mirror
    return "" if bin.start_with?(spinel_cache_root + "/")
    u = capture(["git", "-C", dir, "remote", "get-url", "origin"]).strip
    u.include?(" ") || u.include?("fatal") ? "" : u
  end

  # Does the Spinel in use come from the pinned repository? ("" when it
  # does or cannot be told, else the repository it came from.)
  #: () -> String
  def self.spinel_off_repo
    have = spinel_origin(spinel_bin)
    return "" if have.empty? || same_repo?(have, wanted_spinel_repo)
    have
  end

  # The `gem NAME VERSION` lines: [name, version].
  #: (String) -> Array[Array[String]]
  def self.lock_gems(root)
    out = [["", ""]].first(0)
    f = lock_path(root)
    return out unless File.exist?(f)
    File.read(f).each_line do |l|
      m = l.strip.match(/\Agem\s+([\w.-]+)\s+(\S+)\z/)
      out << [m[1].to_s, m[2].to_s] if m
    end
    out
  end

  #: (String, String, Array[Array[String]], String) -> String
  def self.lock_text(root, rev, gems, repo)
    s = +"# rusp.lock: the Spinel this app is built with. Commit it, like Gemfile.lock.\n" \
         "# `rusp check --fix` builds this revision, `rusp spinel:update [REV]` moves\n" \
         "# the app to another one (docs/tooling.md, \"Pinning Spinel\").\n"
    s << "spinel #{rev}\n"
    s << "spinel_repo #{repo}\n"
    s << "rusp #{RUSP_VERSION}\n"
    if File.exist?(File.join(root, "Gemfile.lock"))
      s << "# gems: pinned in Gemfile.lock\n"
    else
      gems.sort_by { |g| g[0].to_s }.each { |g| s << "gem #{g[0]} #{g[1]}\n" }
    end
    s
  end

  # rev and repo; repo "" keeps the lock's repository (else SPINEL_VERSION's).
  #: (String, String, String) -> void
  def self.lock_write(root, rev, repo)
    r = repo.empty? ? lock_spinel_repo(root) : repo
    r = pinned_spinel_repo if r.empty?
    File.write(lock_path(root), lock_text(root, rev, lock_gems(root), r))
  end

  # After a build resolved the Gemfile (no Gemfile.lock): pins the versions
  # chosen for gems not pinned yet, and drops gems the Gemfile no longer names.
  #: (String, Array[String], Array[Array[String]]) -> void
  def self.lock_record_gems(root, wanted, resolved)
    return if File.exist?(File.join(root, "Gemfile.lock"))
    rev = lock_spinel(root)
    return if rev.empty?
    old = lock_gems(root)
    pins = old.select { |g| wanted.include?(g[0].to_s) }
    resolved.each do |r|
      next if r[1].to_s.empty?
      pins << r unless pins.any? { |g| g[0] == r[0] }
    end
    repo = lock_spinel_repo(root)
    text = lock_text(root, rev, pins, repo.empty? ? pinned_spinel_repo : repo)
    File.write(lock_path(root), text) if text != File.read(lock_path(root))
  end

  # ---- which Spinel ---------------------------------------------------------------

  # Where `rusp spinel:install` puts Spinel builds, one directory per revision.
  #: () -> String
  def self.spinel_cache_root
    e = ENV["RUSP_SPINEL_CACHE"].to_s
    return File.expand_path(e) unless e.empty?
    x = ENV["XDG_CACHE_HOME"].to_s
    base = x.empty? ? File.join(Dir.home, ".cache") : x
    File.join(base, "rusp", "spinel")
  end

  # The installed Spinel of a revision (full or abbreviated), "" if none.
  #: (String) -> String
  def self.spinel_cached(rev)
    return "" if rev.empty?
    root = spinel_cache_root
    f = File.join(root, rev, exe("spinel"))
    return f if File.exist?(f)
    return "" if rev.length >= 40
    Dir.glob(File.join(root, "#{rev}*", exe("spinel"))).sort.each { |g| return g }
    ""
  end

  $rusp_spinel = ""

  # The Spinel this command uses (see the top of this file).
  #: () -> String
  def self.spinel_bin
    $rusp_spinel = spinel_choose if $rusp_spinel.empty?
    $rusp_spinel
  end

  #: () -> String
  def self.spinel_choose
    e = ENV["SPINEL"].to_s
    return File.expand_path(e) unless e.empty?
    rev = lock_spinel(".")
    rev = pinned_spinel if rev.empty? # outside an app, or an app with no lock yet
    f = spinel_cached(rev)
    f.empty? ? SPINEL : f
  end

  # A full commit hash for a revision Spinel reports (`spinel -v` prints an
  # abbreviated one): the installed directory's name, the Spinel checkout's
  # git, or SPINEL_VERSION; else the abbreviation itself.
  #: (String, String) -> String
  def self.spinel_full_rev(bin, short)
    root = spinel_cache_root + "/"
    if bin.start_with?(root)
      name = bin.delete_prefix(root).split("/").first.to_s
      return name if name.match?(/\A[0-9a-f]{40}\z/) && name.start_with?(short)
    end
    out = capture(["git", "-C", File.dirname(bin), "rev-parse", "--verify", "--quiet", "#{short}^{commit}"]).strip
    return out if out.match?(/\A[0-9a-f]{40}\z/)
    pin = pinned_spinel
    return pin if !short.empty? && pin.start_with?(short)
    short
  end

  # ---- the check -------------------------------------------------------------------

  # Every build of an app: the active Spinel must be the locked one. An app
  # without a lock gets one from the Spinel in use (said once: the file is
  # then there; with write false, as in `rusp check`, it is not written).
  # Answers the problem, "" when there is none.
  #: (bool) -> String
  def self.spinel_lock_problem(write)
    bin = spinel_bin
    have = spinel_revision
    return "Spinel at #{bin} does not run (`rusp check --fix` builds the pinned one; or SPINEL=/path/to/spinel)" if have.empty?
    want = lock_spinel(".")
    if want.empty?
      return "" unless write
      full = spinel_full_rev(bin, have)
      origin = spinel_origin(bin)
      lock_write(".", full, origin.empty? ? pinned_spinel_repo : origin)
      status("create", "rusp.lock (Spinel #{full[0, 12]}, the one in use; commit it like Gemfile.lock)")
      return ""
    end
    return "" if ENV["RUSP_SPINEL_UNLOCKED"] == "1"
    return spinel_mismatch_message(want, have, bin) unless spinel_matches?(have, want)
    want_repo = lock_spinel_repo(".")
    have_repo = spinel_origin(bin)
    return "" if want_repo.empty? || have_repo.empty? || same_repo?(want_repo, have_repo)
    "Spinel repository mismatch: this app is locked to Spinel #{want[0, 12]} from #{want_repo} (rusp.lock), " \
      "but the Spinel in use (#{bin}) came from #{have_repo}.\n" \
      "  rusp check --fix               builds it from #{want_repo}" +
      (ENV["SPINEL"].to_s.empty? ? "" : "\n  unset SPINEL                   SPINEL overrides the locked Spinel") +
      "\n  or set spinel_repo in rusp.lock to #{have_repo} if that is the one the app should use"
  end

  #: () -> void
  def self.check_spinel_lock
    need_spinel(cli_command_name) unless $rusp_cli_check # the first time a command needs it (cli/toolchain.rb)
    problem = spinel_lock_problem(!$rusp_cli_check) # `rusp check` writes nothing
    die(problem) unless problem.empty?
    want = lock_spinel(".")
    have = spinel_revision
    spinel_override_note(want)
    origin = spinel_origin(spinel_bin)
    off_repo = !lock_spinel_repo(".").empty? && !origin.empty? && !same_repo?(lock_spinel_repo("."), origin)
    if ENV["RUSP_SPINEL_UNLOCKED"] == "1" && (!spinel_matches?(have, want) || off_repo)
      warn_msg "RUSP_SPINEL_UNLOCKED=1: building with Spinel #{have} (#{spinel_bin}#{off_repo ? ", from #{origin}" : ""}), " \
                   "not #{want[0, 12]} from rusp.lock (the lock is unchanged)"
    end
  end

  # SPINEL set: that Spinel compiles, analyses and runs everything (its
  # Fluxpinel too: dev_interpreter looks beside it), never the one rusp.lock
  # pins. Said once per command when it is not the pinned install itself.
  #: (String) -> void
  def self.spinel_override_note(want)
    return if ENV["SPINEL"].to_s.empty? || $rusp_cli_spinel_noted
    $rusp_cli_spinel_noted = true
    pin = want.empty? ? pinned_spinel : want
    bin = spinel_bin
    return if !pin.empty? && bin == spinel_cached(pin)
    status("spinel", "#{bin} (overrides #{want.empty? ? "the pinned" : "rusp.lock's"} #{pin[0, 10]})")
  end
  $rusp_cli_spinel_noted = false

  #: (String, String, String) -> String
  def self.spinel_mismatch_message(want, have, bin)
    installed = spinel_cached(want)
    use = if installed.empty?
            "  rusp check --fix               builds #{want[0, 12]} into #{spinel_cache_root}; Rusp then uses it here" +
              (ENV["SPINEL"].to_s.empty? ? "" : "\n  unset SPINEL                   SPINEL overrides the locked Spinel")
          else
            "  unset SPINEL                   the locked Spinel is installed (#{installed}) and is used without it"
          end
    "Spinel mismatch: this app is locked to Spinel #{want[0, 12]} (rusp.lock), but the Spinel in use is #{have} (#{bin}).\n" \
      "Rusp does not build an app with another Spinel than its lock. Either use the locked one:\n#{use}\n" \
      "or move the app to the one in use (rebuilds, runs the tests; then commit rusp.lock):\n" \
      "  rusp spinel:update #{have}\n" \
      "or build once without the lock, for an experiment:\n" \
      "  RUSP_SPINEL_UNLOCKED=1 rusp build"
  end

  # ---- rusp spinel:install / spinel:update --------------------------------------

  # Where Spinel is cloned from: RUSP_SPINEL_REPO (a mirror, or a local
  # repository in tests), else the pinned repository.
  #: () -> String
  def self.spinel_repo
    e = ENV["RUSP_SPINEL_REPO"].to_s
    e.empty? ? wanted_spinel_repo : e
  end

  # Installs a revision (cli/spinel_install.sh: clone, checkout, make deps &&
  # make) unless it is there; answers its spinel.
  #: (String) -> String
  def self.spinel_install_rev(rev)
    have = spinel_cached(rev)
    return have unless have.empty?
    script = File.join(RUSP_HOME, "cli/spinel_install.sh")
    die("could not install Spinel #{rev[0, 12]} (see above)") unless system("sh", script, rev, spinel_cache_root, spinel_repo, "", wanted_spinel_repo)
    f = spinel_cached(rev)
    die("Spinel #{rev[0, 12]} was built but #{spinel_cache_root}/#{rev}*/spinel is missing") if f.empty?
    f
  end

  # `rusp spinel:install [REV]`: REV, else the app's lock, else SPINEL_VERSION.
  #: (Array[String]) -> void
  def self.spinel_install_command(args)
    rev = args[0].to_s
    rev = lock_spinel(".") if rev.empty?
    rev = pinned_spinel if rev.empty?
    die("usage: rusp spinel:install [REVISION]  (a commit hash, 7 to 40 hex digits)") unless rev.match?(/\A[0-9a-f]{7,40}\z/)
    f = spinel_install_rev(rev)
    status("spinel", "#{f}")
    want = lock_spinel(".")
    if !want.empty? && spinel_matches?(rev, want)
      say(ENV["SPINEL"].to_s.empty? ? "              this app's builds use it (rusp.lock)" : "              this app's builds use it once SPINEL is unset (SPINEL overrides it)")
    end
  end

  # `rusp spinel:update [REV]`: moves the lock to REV (default: the revision
  # this Rusp is verified with), installing it when needed; rebuilds the app
  # and runs its tests with it. Any failure puts the old lock back.
  #: (Array[String]) -> void
  def self.spinel_update_command(args)
    die("not a Rusp app (no config/routes.rb here)") unless File.exist?("config/routes.rb")
    rev = args[0].to_s
    rev = pinned_spinel if rev.empty?
    die("usage: rusp spinel:update [REVISION]  (a commit hash, 7 to 40 hex digits)") unless rev.match?(/\A[0-9a-f]{7,40}\z/)
    old_text = File.exist?(LOCK_FILE) ? File.read(LOCK_FILE) : ""
    old = lock_spinel(".")
    env = ENV["SPINEL"].to_s
    bin = ""
    unless env.empty?
      $rusp_spinel = File.expand_path(env)
      cur = spinel_revision
      bin = $rusp_spinel if !cur.empty? && spinel_matches?(cur, rev)
    end
    bin = spinel_install_rev(rev) if bin.empty?
    $rusp_spinel = bin
    full = spinel_full_rev(bin, spinel_revision)
    full = rev if full.length < rev.length
    if !old.empty? && spinel_matches?(full, old) && old.length >= full.length
      say "    rusp.lock  already at Spinel #{old[0, 12]}"
      return
    end
    lock_write(".", full, pinned_spinel_repo)
    status("update", "rusp.lock: Spinel #{old.empty? ? "(none)" : old[0, 12]} -> #{full[0, 12]} (#{pinned_spinel_repo})")
    ENV["SPINEL"] = bin # the build and the tests below run with the new Spinel
    ok = system(*self_command, "build")
    ok = system(*self_command, "test") if ok && !test_files.empty?
    ENV["SPINEL"] = env
    unless ok
      if old_text.empty?
        File.delete(LOCK_FILE)
      else
        File.write(LOCK_FILE, old_text)
      end
      die("Spinel #{full[0, 12]}: the #{test_files.empty? ? "build" : "build or the tests"} failed (above); rusp.lock is unchanged" +
          (old.empty? ? "" : " (Spinel #{old[0, 12]})"))
    end
    status("", "built#{test_files.empty? ? "" : " and tested"} with Spinel #{full[0, 12]}. Commit rusp.lock.")
  end

end

module RuspCLI
  # `rusp new`: the lock, from the Spinel in use (SPINEL_VERSION's
  # revision when that Spinel cannot tell).
  #: () -> void
  def self.write_new_lock
    bin = spinel_bin
    have = File.exist?(bin) ? spinel_revision : ""
    rev = have.empty? ? pinned_spinel : spinel_full_rev(bin, have)
    origin = have.empty? ? "" : spinel_origin(bin)
    write(LOCK_FILE, lock_text(".", rev, [["", ""]].first(0), origin.empty? ? pinned_spinel_repo : origin))
  end
end
