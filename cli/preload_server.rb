# frozen_string_literal: true

# `rusp server` from the app's preloader (cli/preload.rb): the app already
# loaded, waiting for the command.
#
# Once a server has run in the app, the preloader keeps one fork ready for
# the next `rusp server`: it wrote the app's sources as `rusp server` does
# (tmp/rusp/main.rb, unless they are fresh), started the app on Fluxpinel
# with RUSP_HOLD=1 and waits. The app loads everything, sets its database
# up when that applies no migration (Rusp.hold), says so on its output and
# waits too, just before it opens its socket. When the command comes, the
# fork runs it as the launcher would, with one difference: where `rusp
# server` would start the app, it gives the waiting one the port and host
# (and the terminal's colour) instead, and copies its output to the
# command's. The first page is served a few milliseconds after the command.
#
# It is used only for the app as it was loaded: the same app stamp as when
# its sources were written, the same databases as when it finished setting
# them up, the same settings (but PORT and HOST, which it is given). Any
# change lets it go (checked on the command, and every two seconds while
# idle) and a new one is made.
module RuspPreloadServer
  HELD = "rusp:held" # the line the waiting app prints (Rusp.hold)
  SERVING = "tmp/rusp_preload/serving" # the preloader's `rusp server`: its pid, port and host
  @spare = nil # {pid:, sock:, app:, db:, env:, ready:}
  @server = 0 # the preloader's running `rusp server`, if any
  @wanted = false
  @checked = 0.0
  @held = nil # in the fork: [app pid, go pipe, its output, its errors, what it printed before it waited]

  #: () -> void
  def self.want!
    @wanted = true
  end

  # The settings a waiting app was started with, as a key: those of a
  # command's but the port and host, which it is given.
  #: (Hash[String, String]) -> String
  def self.env_key(env)
    RuspPreload.env_key(env.reject { |k, _| k == "PORT" || k == "HOST" })
  end

  # ---- in the preloader -----------------------------------------------------

  # In the preloader's idle time: makes the fork when none is ready, marks
  # it ready once its app waits, lets it go when the app changed.
  #: (Hash[String, String]?) -> void
  def self.prepare(env)
    return if !@wanted || env.nil? || @server != 0
    if @spare
      poll
      return
    end
    st = RuspPreload.stamps
    return if st[0].empty?
    parent, child = UNIXSocket.pair
    pid = fork do
      RuspPreload.in_fork(child)
      start_app(child, env)
    end
    child.close
    @spare = { pid: pid, sock: parent, app: st[0], db: "", env: env_key(env), ready: false }
    @checked = RuspPreload.now
    RuspPreload.debug("server: preparing (pid #{pid})")
  end

  # periodic: the check every two seconds that the app is still as the
  # waiting one loaded it (not on a command's path: the command's own
  # stamps are compared there).
  #: (?bool) -> void
  def self.poll(periodic = true)
    s = @spare
    if !s[:ready] && IO.select([s[:sock]], nil, nil, 0)
      line = s[:sock].gets
      return discard if line != "R\n"
      st = RuspPreload.stamps
      return discard if st[0] != s[:app]
      s[:db] = st[1]
      s[:ready] = true
      RuspPreload.debug("server: app waiting (pid #{s[:pid]})")
      return
    end
    return discard unless Process.wait(s[:pid], Process::WNOHANG).nil?
    return unless periodic && s[:ready] && RuspPreload.now - @checked > 2
    @checked = RuspPreload.now
    st = RuspPreload.stamps
    discard if st[0] != s[:app] || st[1] != s[:db]
  rescue SystemCallError, IOError
    discard
  end

  # The waiting app for this `rusp server` command, when it fits: true
  # when the command went to it.
  #: (UNIXSocket, Array[IO], untyped) -> bool
  def self.take(conn, ios, req)
    argv = req.argv
    return false unless %w[server s].include?(argv[0].to_s)
    @wanted = true
    return serving(conn, ios) if @server != 0 && argv.size == 1 && File.exist?(SERVING)
    s = @spare
    return false if s.nil? || @server != 0
    poll(false)
    s = @spare
    fits = s && s[:ready] && plain?(argv) && req.app == s[:app] && req.db == s[:db] && env_key(req.env) == s[:env]
    RuspPreload.debug("server: #{fits ? "the waiting app" : "a new one"}")
    return false unless fits
    @spare = nil
    @server = s[:pid]
    RuspPreload.hand(s[:pid], s[:sock], conn, ios, req)
    true
  end

  # A plain `rusp server` while the preloader's one serves this app: where
  # to open it, instead of a second server on the next port.
  #: (UNIXSocket, Array[IO]) -> bool
  def self.serving(conn, ios)
    pid, port, host = File.read(SERVING).split
    return false unless pid.to_i == @server
    host = "localhost" if host.to_s.empty? || host == "127.0.0.1" || host == "0.0.0.0"
    ios[1].write("=> This app is already served at http://#{host}:#{port} (`rusp server`, pid #{pid}): open it there.\n" \
                 "   `rusp server -p PORT` starts another one.\n")
    RuspPreload.reply(conn, ios, "X0\n")
    true
  rescue SystemCallError, IOError
    false
  end

  # Said by the preloader's `rusp server` once its app serves (RuspCLI.dev_server_interpreted).
  #: (Integer) -> void
  def self.serves(port)
    return if ENV["RUSP_PRELOADED"].to_s.empty?
    File.write(SERVING, "#{Process.pid} #{port} #{ENV["HOST"]}\n")
  rescue SystemCallError
    nil
  end

  # Options a waiting app can take: the port and the host.
  #: (Array[String]) -> bool
  def self.plain?(argv)
    i = 1
    while i < argv.size
      a = argv[i].to_s
      if %w[-p --port -b --binding].include?(a)
        i += 2
      elsif a.start_with?("--port=")
        i += 1
      else
        return false
      end
    end
    true
  end

  # A `rusp server` the preloader runs (from the waiting app or not).
  #: (Integer) -> void
  def self.started(pid)
    @server = pid
  end

  #: (Integer) -> void
  def self.ended(pid)
    return unless pid == @server
    @server = 0
    File.delete(SERVING) if File.exist?(SERVING)
  end

  # The socket of a fork still making its app (ready: it says so on it).
  #: () -> IO?
  def self.waiting_io
    @spare && !@spare[:ready] ? @spare[:sock] : nil
  end

  # No waiting app being made (none, or one that waits already).
  #: () -> bool
  def self.settled?
    @spare.nil? || @spare[:ready]
  end

  #: () -> void
  def self.discard
    return if @spare.nil?
    RuspPreload.debug("server: letting the waiting app go")
    Process.kill("KILL", -@spare[:pid]) rescue nil
    Process.wait(@spare[:pid]) rescue nil
    @spare[:sock].close rescue nil
    @spare = nil
  end

  # ---- in the fork ------------------------------------------------------------

  # Writes the sources (when they are not fresh) and starts the app
  # waiting; tells the preloader once it waits, then takes the command.
  #: (UNIXSocket, Hash[String, String]) -> void
  def self.start_app(sock, env)
    $stdin.reopen(File::NULL)
    ENV.replace(env)
    ENV["RUSP_PRELOADED"] = "1"
    exit!(1) if RuspLauncher.prepare(["server"], preload: true).nil?
    ENV["RUSP_ENV"] ||= "development"
    interp = RuspCLI.dev_runner
    RuspCLI.interpreter_env(interp)
    RuspCLI.dev_loop_env
    cli = [RbConfig.ruby, RUSP_CLI]
    exit!(1) unless RuspCLI.dev_sources_fresh? || RuspCLI.dev_build_sources(cli)
    go_r, go_w = IO.pipe
    out_r, out_w = IO.pipe
    err_r, err_w = IO.pipe
    main = File.join(Dir.pwd, "#{RuspCLI.gen_dir}/main.rb")
    pid = Process.spawn(ENV.to_h.merge("RUSP_HOLD" => "1"), interp, main, in: go_r, out: out_w, err: err_w)
    [go_r, out_w, err_w].each(&:close)
    early = +""
    while (line = out_r.gets)
      break if line == "#{HELD}\n"
      early << line
    end
    exit!(1) if line.nil? # (it stopped before it waited: `rusp server` shows why)
    @held = [pid, go_w, out_r, err_r, early]
    sock.write("R\n")
    RuspPreload.spare(sock)
  rescue SystemExit, StandardError
    exit!(1)
  end

  # In the fork running `rusp server`: the waiting app, or nil.
  #: () -> Array[untyped]?
  def self.held
    return nil if @held.nil?
    return @held if @started
    return (@held = nil) unless Process.wait(@held[0], Process::WNOHANG).nil? # (it stopped: started as usual)
    @held
  rescue SystemCallError
    @held = nil
  end

  # As soon as the fork has the command (before the CLI runs it): the
  # waiting app starts on the port and host the command names, when that
  # port is free (the CLI's own dev_port! then leaves it as it is);
  # otherwise the CLI decides, then go gives it the port it chose.
  #: (Array[String]) -> void
  def self.go_early(argv)
    return if held.nil?
    i = 1
    while i < argv.size
      a = argv[i].to_s
      v = argv[i + 1].to_s
      if %w[-p --port].include?(a)
        ENV["PORT"] = v
        i += 2
      elsif a.start_with?("--port=")
        ENV["PORT"] = a.delete_prefix("--port=")
        i += 1
      elsif %w[-b --binding].include?(a)
        ENV["HOST"] = v
        i += 2
      else
        i += 1
      end
    end
    port = (ENV["PORT"].to_s.empty? ? "3000" : ENV["PORT"].to_s).to_i
    return unless port.between?(1, 65_535) && RuspCLI.port_free?(port)
    start(port)
    $rusp_preload_port = port
    pid = @held[0]
    at_exit { Process.kill("TERM", pid) rescue nil unless @held.nil? } # (the command stopped before it took the app: no app left serving)
  end
  $rusp_preload_port = 0 # the port the waiting app was given (RuspCLI.dev_port! leaves it)

  #: (Integer) -> void
  def self.start(port)
    col = ENV["RUSP_LOG_COLOR"].to_s
    col = "1" if col.empty? && $stderr.tty? && ENV["NO_COLOR"].to_s.empty?
    line = ["PORT=#{port}"]
    line << "HOST=#{ENV["HOST"]}" unless ENV["HOST"].to_s.empty?
    line << "RUSP_LOG_COLOR=#{col}" unless col.empty?
    @held[1].write(line.join("\t") + "\n")
    @held[1].flush
    @started = true
  end
  @started = false

  # Where `rusp server` would start the app: the waiting one, started now
  # unless go_early did, its output copied to the command's from here on
  # (after the command's own first lines). Its pid.
  #: () -> Integer
  def self.go
    start((ENV["PORT"].to_s.empty? ? "3000" : ENV["PORT"].to_s).to_i) unless @started
    pid, _go_w, out_r, err_r, early = @held
    @held = nil
    $stdout.write(early)
    copy(out_r, $stdout)
    copy(err_r, $stderr)
    pid
  end

  #: (IO, IO) -> void
  def self.copy(from, to)
    Thread.new do
      loop do
        to.write(from.readpartial(65_536))
        to.flush
      end
    rescue EOFError, SystemCallError, IOError
      nil
    end
  end
end
