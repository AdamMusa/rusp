# frozen_string_literal: true

# The app's preloader: warm development commands in about a millisecond.
#
# The first command run in an app from a terminal (generate, routes, the db:
# tasks, server, runner...) starts it in the background once it is done: a
# process per app holding the rusp command's Ruby already loaded, listening
# on tmp/rusp_preload/sock (the folder is the user's alone, 0700). The next
# command goes through exe/rusp's sh lines to tmp/rusp_preload/client, a
# small C program (cli/preload_client.c, compiled once per Rusp version into
# the cache): it sends the command line, folder and environment with its
# standard input, output and error, and the preloader's command runs in a
# fork made ahead of time, with them, exactly as the launcher would run it.
# No Ruby starts and nothing loads.
#
# Nothing it answers is stale. The client hashes every file the app is made
# of (path, size, modification time) and the Rusp files the preloader holds
# in memory (tmp/rusp_preload/watch) on every command, in a fraction of a
# millisecond, and sends the stamps along:
#   * Rusp's files changed (an upgrade, a framework edit): the command runs
#     through the launcher instead, and this preloader stops;
#   * answers kept from an earlier run -- `rusp routes`' table, `rusp
#     db:migrate` with nothing to apply -- are given only for the same app
#     stamp, the same databases (their files' stamp) and the same settings;
#     it works them out again in the background after each command;
#   * `rusp server` starts on an app process that loaded the app's current
#     sources (cli/preload_server.rb), or as it always does.
#
# It stops after RUSP_PRELOAD_IDLE seconds without a command (1800), with
# `rusp stop`, and when its socket is removed. RUSP_PRELOAD=0 runs every
# command without it (and starts none); CI set does too unless
# RUSP_PRELOAD=1, which also starts it when no terminal is attached.
require "socket"

module RuspPreload
  DIR = "tmp/rusp_preload"
  SOCK = "#{DIR}/sock"
  NO_DB = "cbf29ce484222325" # the client's db stamp when the app has no SQLite file
  NEXT_MIGRATE = "#{DIR}/migrate_next" # what the next db:migrate says, written by one that applied migrations (Rusp.run)
  # What a fork of the preloader runs: the commands that start the app's
  # code or write the app's files. The rest (new, build, console, lsp,
  # check...) go through the launcher.
  COMMANDS = %w[generate g destroy d routes server s runner r about notes stats config tasks -T stop].freeze
  # Settings that differ between two terminals (or two runs) without
  # changing what a command does: left out of the key of a kept answer.
  VOLATILE = %w[
    RUSP_STARTED_AT RUSP_PRELOAD_EXE RUSP_PRELOAD_FALLBACK RUSP_PRELOADED RUSP_PRELOAD RUSP_NESTED RUSP_LAUNCHER _ SHLVL PWD OLDPWD
    TERM_SESSION_ID ITERM_SESSION_ID TMUX_PANE WINDOWID SECURITYSESSIONID COLUMNS LINES __CFBundleIdentifier
    Apple_PubSub_Socket_Render TERM_PROGRAM_VERSION RUSP_HOME RUSP_DEFAULT_SPINEL RUSP_RUNTIME_CACHE RUSP_CLI RUSP_GEM_PATH
    RUSP_PRELOAD_SERVER RUSP_PRELOAD_DEBUG RUSP_PRELOAD_IDLE RUSP_MIGRATE_NEXT
  ].freeze

  $rusp_preload_env = {} # the launcher's settings the preloaded CLI loaded with (RuspLauncher.prepare compares them)

  # ---- starting it ----------------------------------------------------------

  # Is a preloader wanted for this app (RUSP_PRELOAD, CI, a terminal)?
  #: () -> bool
  def self.wanted?
    v = ENV["RUSP_PRELOAD"].to_s
    return false if v == "0" || !ENV["RUSP_PRELOADED"].to_s.empty? || $rusp_nested
    return false if !ENV["CI"].to_s.empty? && v != "1"
    return false if RuspCLI.windows_host? || !Process.respond_to?(:fork)
    return false unless defined?(RuspLauncher) # (a clone's bin/rusp: the launcher, exe/rusp, starts and serves it)
    return false unless File.file?("config/routes.rb")
    v == "1" || $stdout.tty? || $stderr.tty?
  end

  # Is this app's preloader listening?
  #: () -> bool
  def self.running?
    UNIXSocket.new(SOCK).close
    true
  rescue SystemCallError, IOError, ArgumentError
    false
  end

  # Starts the preloader once this command ends (its settings as they are
  # now, before the command changes any).
  #: () -> void
  def self.start_later
    return unless wanted?
    env = ENV.to_h
    dir = Dir.pwd
    if %w[server s].include?($rusp_cli_cmd)
      # (started once the app serves: RuspCLI.dev_server_interpreted)
      $rusp_preload_start = [env.merge("RUSP_PRELOAD_SERVER" => "1"), dir]
    else
      at_exit { start(env, dir) }
    end
  end

  # `rusp server`, once the app serves: the preloader, which then keeps an
  # app waiting for the next one (cli/preload_server.rb).
  #: () -> void
  def self.start_after_server
    return if $rusp_preload_start.nil?
    env, dir = $rusp_preload_start
    $rusp_preload_start = nil
    start(env, dir)
  end
  $rusp_preload_start = nil

  #: (Hash[String, String], String) -> void
  def self.start(env = ENV.to_h, dir = Dir.pwd)
    return if running?
    RuspCLI.mkdir_p(File.join(dir, DIR))
    File.chmod(0o700, File.join(dir, DIR))
    env = env.reject { |k, _| %w[RUSP_NESTED RUSP_STARTED_AT RUSP_CLI_REPORT RUSP_PRELOAD_FALLBACK RUSP_PRELOAD_EXE].include?(k) }
    log = File.join(dir, DIR, "log")
    pid = Process.spawn(env, RbConfig.ruby, RUSP_CLI, "__preload", chdir: dir, pgroup: true, unsetenv_others: true,
                                                                   in: File::NULL, out: [log, "w"], err: [:child, :out])
    Process.detach(pid)
  rescue SystemCallError
    nil # (no preloader: the commands run as they always did)
  end

  # `rusp stop` run without the preloader (RUSP_PRELOAD=0, or none
  # listening): the one whose pid file names a live preloader is stopped.
  #: () -> void
  def self.stop_command
    f = "#{DIR}/pid"
    pid = File.exist?(f) ? File.read(f).to_i : 0
    if pid > 0 && running?
      Process.kill("TERM", pid)
      RuspCLI.say "Stopped the preloader (pid #{pid})."
    else
      RuspCLI.say "No preloader is running for this app."
    end
  rescue SystemCallError
    RuspCLI.say "No preloader is running for this app."
  end

  # ---- the preloader ----------------------------------------------------------

  @pid = 0
  @srv = nil
  @lock = nil
  @code = ""
  @spare = nil # [pid, socket]: a fork waiting for the next command
  @running = {} # pid => the client's socket
  @answers = {} # key => what the command printed (stdout), kept from a run
  @last_env = nil # the last command's settings (the background refresh runs with them)
  @last_at = 0.0
  @stopping = false
  @dirty = false
  @refresh = nil # [pid, key, stamp] of the background run working an answer out
  @wake_r = nil
  @wake_w = nil

  # RUSP_PRELOAD_DEBUG=1: what it does, in tmp/rusp_preload/log.
  #: (String) -> void
  def self.debug(msg)
    return if ENV["RUSP_PRELOAD_DEBUG"].to_s.empty?
    $stdout.puts "#{Time.now.strftime("%H:%M:%S.%L")} #{msg}"
    $stdout.flush
  end

  #: () -> Float
  def self.now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  #: () -> void
  def self.serve
    @pid = Process.pid
    $PROGRAM_NAME = "rusp preloader (#{Dir.pwd})"
    RuspCLI.mkdir_p(DIR)
    File.chmod(0o700, DIR)
    @lock = File.open("#{DIR}/lock", File::RDWR | File::CREAT, 0o600)
    unless @lock.flock(File::LOCK_EX | File::LOCK_NB)
      exit(0) if running? # (another one serves)
      @lock.flock(File::LOCK_EX) # (the one before is stopping, a command of its own still running: next)
      exit(0) if running?
    end
    %w[RUSP_HOME RUSP_DEFAULT_SPINEL RUSP_RUNTIME_CACHE RUSP_CLI].each { |k| $rusp_preload_env[k] = ENV[k].to_s }
    warm
    client = client_binary
    exit(1) if client.empty?
    link = "#{DIR}/client"
    File.delete(link) if File.symlink?(link) || File.exist?(link)
    File.symlink(client, link)
    File.write("#{DIR}/watch", watch_list.join("\n") + "\n")
    @code = stamps[2]
    File.delete(SOCK) if File.exist?(SOCK) || File.symlink?(SOCK)
    @srv = UNIXServer.new(SOCK)
    @sock_ino = File.stat(SOCK).ino
    File.write("#{DIR}/pid", "#{@pid}\n")
    @wake_r, @wake_w = IO.pipe
    @last_env = ENV.to_h.reject { |k, _| k == "RUSP_PRELOAD_SERVER" }
    RuspPreloadServer.want! if ENV["RUSP_PRELOAD_SERVER"] == "1"
    %w[INT TERM HUP].each { |s| trap(s) { @stopping = true; wake } }
    @last_at = now
    loop_forever
  ensure
    cleanup if Process.pid == @pid
  end

  #: () -> void
  def self.cleanup
    begin
      File.delete(SOCK) if @sock_ino && File.exist?(SOCK) && File.stat(SOCK).ino == @sock_ino
    rescue SystemCallError
      nil
    end
    kill_spare
    RuspPreloadServer.discard
    @running.each_key { |pid| Process.kill("HUP", -pid) rescue nil }
  end

  #: () -> void
  def self.wake
    @wake_w.write_nonblock(".", exception: false) if @wake_w
  end

  # The requires and probes every command would repeat, done once here.
  #: () -> void
  def self.warm
    %w[yaml erb json fileutils open3 set tempfile digest shellwords time].each do |lib|
      require lib
    rescue LoadError
      nil
    end
    interp = RuspCLI.dev_interpreter
    RuspLoad.problem(interp) unless interp.empty? # (memoized: each command would run it --version)
  rescue StandardError, SystemExit
    nil
  end

  # Rusp's files this process holds in memory: when one changes, the next
  # command runs through the launcher and this preloader stops. In a
  # checkout every file of Rusp's cli/, lib/ and gems/ (their code reaches
  # the kept answers and the waiting app); an installed gem's files do not
  # change (another version is another folder, and the app's rusp.lock,
  # which picks it, is watched), so there only the launcher and Fluxpinel:
  # each file costs every command a stat.
  #: () -> Array[String]
  def self.watch_list
    files = [RUSP_CLI, File.expand_path("rusp.lock")]
    if File.exist?(File.join(RUSP_HOME, "rusp.gemspec"))
      home = File.expand_path(RUSP_HOME) + "/"
      files.concat($LOADED_FEATURES.select { |f| f.start_with?(home) })
      files << File.join(RUSP_HOME, "lib/rusp.rb") << File.join(RUSP_HOME, "cli/preload_client.c")
      files.concat(Dir.glob(File.join(RUSP_HOME, "{lib,gems}/**/*.{rb,erb,c,h,js,css}")))
    end
    interp = RuspCLI.dev_interpreter
    files << interp unless interp.empty?
    files.map { |f| File.expand_path(f) }.uniq.sort
  rescue StandardError
    [RUSP_CLI]
  end

  # [app, databases, Rusp] stamps, as the client works them out.
  #: () -> Array[String]
  def self.stamps
    out = IO.popen([File.expand_path("#{DIR}/client"), "--rusp-hash", Dir.pwd], &:read).to_s.split
    out.size == 3 ? out : ["", "", ""]
  rescue SystemCallError
    ["", "", ""]
  end

  # The client, compiled once per source and platform into the cache.
  #: () -> String
  def self.client_binary
    src = File.join(RUSP_HOME, "cli/preload_client.c")
    key = Rusp::Digest::SHA256.hexdigest(File.read(src) + RUBY_PLATFORM)[0, 16].to_s
    dir = File.join(RUSP_CACHE_DIR, "preload")
    bin = File.join(dir, "client-#{key}")
    return bin if File.executable?(bin)
    RuspCLI.mkdir_p(dir)
    tmp = "#{bin}.#{Process.pid}"
    cc = ENV["CC"].to_s.empty? ? "cc" : ENV["CC"].to_s
    return "" unless system(cc, "-O2", "-o", tmp, src, out: File::NULL, err: $stderr)
    File.rename(tmp, bin)
    bin
  rescue SystemCallError
    ""
  end

  #: () -> void
  def self.loop_forever
    idle = ENV["RUSP_PRELOAD_IDLE"].to_s.empty? ? 1800 : ENV["RUSP_PRELOAD_IDLE"].to_i
    until @stopping && @running.empty?
      fork_spare if @spare.nil? && !@stopping
      # (the waiting `rusp server` app first; the kept answers once it waits)
      RuspPreloadServer.prepare(@last_env) if @running.empty? && @refresh.nil? && !@stopping
      refresh_answers if @dirty && @running.empty? && @refresh.nil? && !@stopping && RuspPreloadServer.settled?
      ready = IO.select([@srv, @wake_r, RuspPreloadServer.waiting_io].compact, nil, nil, 1.0)
      if ready
        @wake_r.read_nonblock(64, exception: false) if ready[0].include?(@wake_r)
        if @srv && ready[0].include?(@srv)
          conn = @srv.accept_nonblock(exception: false)
          handle(conn) if conn.is_a?(UNIXSocket)
        end
      end
      reap_refresh
      @stopping = true if @running.empty? && now - @last_at > idle
      @stopping = true unless socket_ours?
      close_listener if @stopping
    end
  end

  #: () -> bool
  def self.socket_ours?
    File.stat(SOCK).ino == @sock_ino
  rescue SystemCallError
    false
  end

  #: () -> void
  def self.close_listener
    return if @srv.nil?
    @srv.close
    @srv = nil
    File.delete(SOCK) if socket_ours?
  rescue SystemCallError, IOError
    nil
  end

  # ---- one command --------------------------------------------------------------

  Request = Struct.new(:started, :cwd, :app, :db, :code, :argv, :env)

  # The request the client sent: its header with the three descriptors, then
  # the command line, folder, stamps and environment, NUL-separated.
  #: (UNIXSocket) -> Array[untyped]
  def self.read_request(conn)
    msg, _, _, *ctl = conn.recvmsg(8, 0, 64, scm_rights: true)
    ios = ctl.flat_map { |c| c.unix_rights || [] }
    msg = msg.to_s
    msg += conn.read(8 - msg.bytesize).to_s if msg.bytesize < 8
    return nil unless msg.start_with?("RUSP") && ios.size == 3
    body = conn.read(msg.byteslice(4, 4).unpack1("N")).to_s
    f = body.split("\0", -1)
    i = 6
    argc = f[i].to_i
    argv = f[i + 1, argc] || []
    i += 1 + argc
    envc = f[i].to_i
    env = {}
    (f[i + 1, envc] || []).each do |kv|
      k, v = kv.split("=", 2)
      env[k] = v.to_s unless k.to_s.empty?
    end
    [Request.new(f[1].to_f, f[2].to_s, f[3].to_s, f[4].to_s, f[5].to_s, argv, env), ios]
  rescue SystemCallError, IOError, ArgumentError, TypeError
    nil
  end

  #: (UNIXSocket) -> void
  def self.handle(conn)
    # (the folder is the user's alone; a peer of another user is refused anyway)
    uid, = conn.getpeereid
    return conn.close unless uid == Process.euid
    req, ios = read_request(conn)
    return conn.close if req.nil?
    @last_at = now
    if req.code != @code || @stopping
      # Rusp's own files changed: the launcher runs this one, and the next
      # command in a terminal starts a preloader on the new files
      @stopping = true
      return reply(conn, ios, "F\n")
    end
    return reply(conn, ios, "F\n") unless served?(req.argv)
    @last_env = req.env
    return stop(conn, ios) if req.argv[0] == "stop"
    out = answer(req)
    debug("#{req.argv.join(" ")}: #{out ? "kept answer" : "fork"} (#{answer_key(req)[0, 60]})")
    return answered(conn, ios, req, out) if out
    return if RuspPreloadServer.take(conn, ios, req)
    dispatch(conn, ios, req)
  end

  #: (Array[String]) -> bool
  def self.served?(argv)
    c = argv[0].to_s
    return false if argv.include?("--help") || argv.include?("-h")
    return false if %w[server s].include?(c) && (argv.include?("-d") || argv.include?("--daemon"))
    COMMANDS.include?(c) || c.start_with?("db:")
  end

  #: (UNIXSocket, Array[IO], String) -> void
  def self.reply(conn, ios, text)
    conn.write(text)
    conn.write("X0\n") if text == "F\n"
  rescue SystemCallError, IOError
    nil
  ensure
    ios.each { |io| io.close rescue nil }
    conn.close rescue nil
  end

  #: (UNIXSocket, Array[IO]) -> void
  def self.stop(conn, ios)
    ios[1].write("Stopped the preloader (pid #{@pid}).\n") rescue nil
    @stopping = true
    reply(conn, ios, "X0\n")
  end

  # The command in the fork made ahead of time: the client's socket and
  # descriptors and the request go to it; this process waits for it and
  # gives the client its exit status.
  #: (UNIXSocket, Array[IO], Request) -> void
  def self.dispatch(conn, ios, req)
    kill_refresh # (its build writes where the command's does)
    RuspPreloadServer.discard unless RuspPreloadServer.settled? # (so does a waiting app's still being made)
    fork_spare if @spare.nil?
    pid, sock = @spare
    @spare = nil
    RuspPreloadServer.started(pid) if %w[server s].include?(req.argv[0].to_s)
    hand(pid, sock, conn, ios, req)
  end

  # Gives a fork waiting for a command this one: the client's socket and
  # descriptors, then the request; this process waits for it.
  #: (Integer, UNIXSocket, UNIXSocket, Array[IO], Request) -> void
  def self.hand(pid, sock, conn, ios, req)
    tee = answer_key(req).empty? ? nil : tee_out(ios[1])
    if req.argv == ["db:migrate"]
      File.delete(NEXT_MIGRATE) if File.exist?(NEXT_MIGRATE)
      req.env = req.env.merge("RUSP_MIGRATE_NEXT" => File.expand_path(NEXT_MIGRATE))
    end
    begin
      sock.send_io(conn)
      (tee ? [ios[0], tee[0], ios[2]] : ios).each { |io| sock.send_io(io) }
      body = Marshal.dump([req.started, req.cwd, req.argv, req.env])
      sock.write([body.bytesize].pack("N") + body)
    rescue SystemCallError, IOError
      Process.kill("KILL", pid) rescue nil
      return reply(conn, ios, "F\n")
    ensure
      sock.close rescue nil
      (tee ? [ios[0], ios[2], tee[0]] : ios).each { |io| io.close rescue nil }
    end
    watch(pid, conn, tee && [req, tee])
    wake # (the next spare, forked by the main loop)
  end

  # A command whose answer can be kept writes into a pipe this process
  # copies to the client's output as it comes, keeping the text:
  # [the pipe's write end, the copying thread, the text].
  #: (IO) -> Array[untyped]
  def self.tee_out(out)
    r, w = IO.pipe
    text = +""
    th = Thread.new do
      begin
        while (chunk = r.readpartial(65_536))
          text << chunk
          out.write(chunk)
        end
      rescue EOFError, SystemCallError, IOError
        nil
      ensure
        r.close rescue nil
        out.close rescue nil
      end
    end
    [w, th, text]
  end

  # Is the app's database one SQLite file the db stamp covers? (Another
  # database changes without a file here: its db:migrate is never kept.)
  #: (Request) -> bool
  def self.sqlite_only?(req)
    return false if req.db.empty? || req.db == NO_DB
    url = req.env["DATABASE_URL"].to_s
    return false unless url.empty? || url.start_with?("sqlite")
    return false unless Dir.glob("db/*_migrate").empty?
    yml = "config/database.yml"
    return true unless File.exist?(yml)
    text = File.read(yml)
    !text.match?(/adapter:\s*["']?(postgres|postgis|mysql|trilogy)/)
  rescue SystemCallError
    false
  end

  # After a command that ran with tee_out: its answer kept when it succeeded
  # with one to keep and the app (and its databases) are as it found them.
  #: (Request, Array[untyped], Process::Status) -> void
  def self.keep(req, tee, st)
    return unless st.success?
    text = tee[2]
    return if req.argv == ["db:migrate"] && !sqlite_only?(req)
    if req.argv == ["db:migrate"] && File.file?(NEXT_MIGRATE)
      # (it applied migrations: what the next one says, as it wrote it)
      text = File.read(NEXT_MIGRATE)
      File.delete(NEXT_MIGRATE)
      now_st = stamps
      k = key("db:migrate", now_st[0], now_st[1], req.env)
      @answers[k] = text unless k.empty? || !Dir.glob("db/*_migrate").empty?
      return
    end
    return if req.argv == ["db:migrate"] && !text.start_with?("Nothing to migrate")
    return if req.argv == ["db:migrate"] && !Dir.glob("db/*_migrate").empty?
    now_st = stamps
    return unless now_st[0] == req.app && now_st[1] == req.db
    k = answer_key(req)
    @answers[k] = text.dup unless k.empty?
  end

  # Waits for the command, then tells the client how it ended; a client
  # that goes away (its terminal closed) takes the command with it.
  #: (Integer, UNIXSocket) -> void
  def self.watch(pid, conn, tee = nil)
    @running[pid] = conn
    Thread.new do
      begin
        conn.read(1) # (EOF: the client ended first)
        Process.kill("HUP", -pid) if @running.key?(pid)
      rescue SystemCallError, IOError
        nil
      end
    end
    Thread.new do
      _, st = Process.wait2(pid)
      if tee
        tee[1][1].join(5) # (what the command printed, all of it, before the client ends)
        keep(tee[0], tee[1], st) # (before the client ends: the next command may come at once)
      end
      begin
        conn.write(st.signaled? ? "K#{st.termsig}\n" : "X#{st.exitstatus}\n")
      rescue SystemCallError, IOError
        nil
      end
      conn.close rescue nil
      @running.delete(pid)
      @dirty = true
      @last_at = now
      RuspPreloadServer.ended(pid)
      wake
    end
  end

  #: () -> void
  def self.fork_spare
    parent, child = UNIXSocket.pair
    pid = fork do
      in_fork(child)
      spare(child)
    end
    child.close
    @spare = [pid, parent]
  end

  # What a fork of the preloader lets go of first: the listening socket,
  # the lock, the other forks' sockets, the preloader's traps.
  #: (*IO) -> void
  def self.in_fork(*keep)
    # Every descriptor the preloader holds but `keep` and the standard three:
    # a client's output it copies (tee_out) left open here would keep that
    # client's pipe open after its command ended.
    std = [$stdin, $stdout, $stderr, STDIN, STDOUT, STDERR].map { |io| io.fileno rescue -1 }
    ObjectSpace.each_object(IO) do |io|
      next if keep.include?(io) || io.closed?
      next if std.include?(io.fileno)
      io.close rescue nil
    rescue IOError
      nil
    end
    @srv = @lock = @wake_r = @wake_w = @spare = nil
    @running = {}
    %w[INT TERM HUP].each { |s| trap(s, "DEFAULT") }
    Process.setsid # (its own session: the client passes Ctrl-C on to its group)
  end

  #: () -> void
  def self.kill_spare
    return if @spare.nil?
    Process.kill("KILL", @spare[0]) rescue nil
    Process.wait(@spare[0]) rescue nil
    @spare[1].close rescue nil
    @spare = nil
  end

  # The fork made ahead of time: waits for a command, then runs it.
  #: (UNIXSocket) -> void
  def self.spare(sock)
    conn = sock.recv_io(UNIXSocket)
    ios = Array.new(3) { sock.recv_io }
    body = sock.read(sock.read(4).to_s.unpack1("N").to_i).to_s
    started, cwd, argv, env = Marshal.load(body) # (from the preloader: this user's own process)
    sock.close
    run(conn, ios, started, cwd, argv, env)
  rescue SystemCallError, IOError, TypeError, ArgumentError
    exit!(1) # (the preloader went away before a command came)
  end

  # Runs the command as the launcher would: the client's descriptors,
  # folder and settings, its start time, then the CLI.
  #: (UNIXSocket, Array[IO], Float, String, Array[String], Hash[String, String]) -> void
  def self.run(conn, ios, started, cwd, argv, env)
    conn.write("P#{Process.pid}\n")
    $stdin.reopen(ios[0])
    $stdout.reopen(ios[1])
    $stderr.reopen(ios[2])
    ios.each(&:close)
    ENV.replace(env)
    ENV["RUSP_PRELOADED"] = "1"
    ENV["RUSP_STARTED_AT"] = started.to_s
    $rusp_t0 = now - [Time.now.to_f - started, 0.0].max
    $rusp_nested = !ENV["RUSP_NESTED"].to_s.empty?
    $rusp_toolchain_fixing = ENV["RUSP_TOOLCHAIN_FIX"].to_s == "1"
    Dir.chdir(cwd)
    RuspPreloadServer.go_early(argv) if %w[server s].include?(argv[0].to_s) # (the waiting app: its socket first)
    $PROGRAM_NAME = (["rusp"] + argv).join(" ") # (as ps shows the command run without the preloader)
    argv = RuspLauncher.prepare(argv, preload: true)
    if argv.nil?
      conn.write("F\n")
      conn.close
      exit!(0)
    end
    conn.close
    RuspCLI.main(argv)
  end

  # ---- answers kept from a run --------------------------------------------------------

  # The commands whose answer this process keeps: their output depends on
  # the app's files (and for db:migrate its databases) and settings alone.
  #: (Request) -> String
  def self.answer_key(req)
    case req.argv
    when ["routes"] then key("routes", req.app, "", req.env)
    when ["db:migrate"] then key("db:migrate", req.app, req.db, req.env)
    else ""
    end
  end

  #: (String, String, String, Hash[String, String]) -> String
  def self.key(cmd, app, db, env)
    return "" if app.empty?
    "#{cmd}|#{app}|#{db}|#{env_key(env)}"
  end

  #: (Hash[String, String]) -> String
  def self.env_key(env)
    s = +""
    env.keys.sort.each { |k| s << k << "=" << env[k].to_s << "\0" unless VOLATILE.include?(k) }
    Rusp::Digest::SHA256.hexdigest(s).to_s
  end

  #: (Request) -> String?
  def self.answer(req)
    k = answer_key(req)
    k.empty? ? nil : @answers[k]
  end

  # A kept answer: what the command printed, then the line saying its time.
  #: (UNIXSocket, Array[IO], Request, String) -> void
  def self.answered(conn, ios, req, out)
    ios[1].write(out)
    t = RuspCLI.duration_text([Time.now.to_f - req.started, 0.0].max)
    line = "done in #{t}"
    off = !req.env["NO_COLOR"].to_s.empty? || !req.env["RUSP_NO_COLOR"].to_s.empty? || req.env["TERM"].to_s == "dumb"
    line = "\e[2m#{line}\e[0m" if !off && ios[2].tty?
    ios[2].write(line + "\n") if req.env["RUSP_NESTED"].to_s.empty?
    reply(conn, ios, "X0\n")
  rescue SystemCallError, IOError
    reply(conn, ios, "X1\n")
  end

  # After a command: work out the kept answers again in a fork, in the
  # background, with the last command's settings (routes; db:migrate in a
  # mode that applies nothing and answers only when nothing is pending).
  # Kept only when the app and its databases did not change meanwhile.
  #: () -> void
  def self.refresh_answers
    @dirty = false
    return if @last_env.nil?
    jobs = [["routes"], ["db:migrate"]]
    jobs.pop unless Dir.glob("db/*_migrate").empty? # (several databases: each command asks them)
    todo = jobs.reject do |argv|
      st = stamps
      k = key(argv[0], st[0], argv == ["db:migrate"] ? st[1] : "", @last_env)
      k.empty? || @answers.key?(k)
    end
    return if todo.empty?
    argv = todo[0]
    st = stamps
    r, w = IO.pipe
    env = @last_env.merge("RUSP_NESTED" => "1", "RUSP_MIGRATE_DRY" => argv == ["db:migrate"] ? "1" : nil).compact
    pid = fork do
      in_fork(w)
      null = File.open(File::NULL, "r+")
      begin
        run(File.open(File::NULL, "w"), [null.dup, w, null.dup], Time.now.to_f, Dir.pwd, argv, env)
      rescue SystemExit => e
        exit!(e.status)
      end
      exit!(0)
    end
    w.close
    out = +""
    reader = Thread.new do
      out << r.read.to_s
    rescue IOError, SystemCallError
      nil # (stopped: a command came)
    end
    @refresh = [pid, argv, st, reader, out, r]
    @dirty = true if todo.size > 1 # (the next one after this)
  end

  #: () -> void
  def self.reap_refresh
    return if @refresh.nil?
    pid, argv, st, reader, out, r = @refresh
    done = Process.wait2(pid, Process::WNOHANG)
    return if done.nil?
    reader.join
    r.close rescue nil
    @refresh = nil
    debug("refresh #{argv.join(" ")}: #{done[1].inspect}")
    return unless done[1].success?
    after = stamps
    debug("refresh stamps #{st.inspect} -> #{after.inspect}")
    return unless after == st # (changed meanwhile: worked out again later)
    @answers[key(argv[0], st[0], argv == ["db:migrate"] ? st[1] : "", @last_env)] = out.dup
    @dirty = true
  rescue SystemCallError
    @refresh = nil
  end

  #: () -> void
  def self.kill_refresh
    return if @refresh.nil?
    Process.kill("KILL", -@refresh[0]) rescue nil
    Process.wait(@refresh[0]) rescue nil
    @refresh[5].close rescue nil
    @refresh = nil
    @dirty = true
  end
end
