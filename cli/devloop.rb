# `rusp server`'s development loop around the app it runs on Fluxpinel:
# what the browser and the terminal are told after each change.
#
#   tmp/rusp_dev/build.txt   `rusp build --sources` failed: its output (the
#                            previous version keeps serving)
#   tmp/rusp_dev/sources.log the last good `rusp build --sources`'s output,
#                            said again when `rusp server` starts on those
#                            sources (dev_sources_fresh?)
#   tmp/rusp_dev/boot.txt    the new code did not boot on a reload (written by
#                            the app: lib/rusp/server/dev_loop.rb)
#   tmp/rusp_dev/check.txt   the errors the language server's checks find
#                            (Blog.ne: did you mean 'new'?), one per line:
#                            while there are any, every request gets them;
#                            warnings.txt their warnings (the terminal only)
#   tmp/rusp_dev/change.txt  "<n> <kind>": the last change, its kind "css",
#                            "asset", "js", "view", "code" or "full" (dev_change_kind),
#                            so the page does no more than that change needs;
#                            changed.txt its files, one per line
#
# The app (development builds only) reads these: pages get the live-reload
# client, an HTML request while build.txt or boot.txt exists gets the
# development error page, and /rusp/dev/live answers the client. When any
# of them changes, `rusp server` posts /rusp/dev/notify to the app
# (dev_push_poll), which pushes the news to every open page over its
# WebSocket: nothing travels while nothing changes.
module RuspCLI
  DEV_STATE = "tmp/rusp_dev"
  $rusp_cli_dev_check_pid = 0
  $rusp_cli_dev_changes = 0
  $rusp_cli_dev_texts = { "" => "" } # the app's Ruby files as the running app loaded them
  $rusp_cli_dev_texts.delete("")
  $rusp_cli_dev_patched = [""].first(0) # files whose methods tmp/rusp/dev_patch.rb redefines
  $rusp_cli_dev_views_failed = false # build.txt holds the views' error (`rusp build --views`), not the sources'

  # Folders whose classes a method edit can patch in place.
  DEV_PATCHABLE = %w[app/controllers/ app/helpers/ app/models/ app/jobs/ app/mailers/ app/channels/ app/components/ app/live/].freeze

  # Templates a running app loads again (`rusp build --views`): the views
  # (Jbuilder's too), and the live views' and components' beside their classes.
  #: (String) -> bool
  def self.dev_template?(f)
    return true if f.end_with?(".json.jbuilder") && f.start_with?("app/views/")
    f.end_with?(".erb") && (f.start_with?("app/views/") || f.start_with?("app/live/") || f.start_with?("app/components/"))
  end

  # Remembers the app's Ruby as the app now runs it (after a full build).
  #: () -> void
  def self.dev_snapshot
    $rusp_cli_dev_texts.clear
    $rusp_cli_dev_patched.clear
    Dir.glob("app/**/*.rb").each { |f| $rusp_cli_dev_texts[f] = File.read(f) }
    p = File.join(gen_dir, "dev_patch.rb")
    File.delete(p) if File.exist?(p)
  end

  # A Ruby file's shape without its method bodies, the methods it defines
  # and, per method: [nesting ("class A\nmodule B"), its text, visibility, name].
  # The shape is "" when the file isn't one a method patch can follow
  # (concerns' blocks, class << self, code outside a class).
  #: (String) -> Array[Array[String]]
  def self.dev_code_parts(text)
    out = [[""]].first(0)
    skel = +""
    stack = [""].first(0)
    inds = [0].first(0)
    vis = [""].first(0)
    lines = text.split("\n", -1)
    i = 0
    bad = text.include?("included do") || text.include?("class_methods do") || text.include?("class << self") || text.include?("<<~") || text.include?("<<-")
    while i < lines.size
      l = lines[i].to_s
      st = l.strip
      ind = l.length - l.lstrip.length
      if (m = st.match(/\A(class|module)\s+((?:::)?[A-Z][\w:]*)/)) && !st.match?(/\bend\s*\z/)
        stack << "#{m[1]} #{m[2]}"
        inds << ind
        vis << "public"
        skel << l << "\n"
      elsif st.match?(/\Aend\b/) && !inds.empty? && inds.last == ind
        stack.pop
        inds.pop
        vis.pop
        skel << l << "\n"
      elsif st.match?(/\A(private|protected|public)\z/) && !vis.empty?
        vis[vis.size - 1] = st
        skel << l << "\n"
      elsif (m = st.match(/\A(?:(private|protected|public)\s+)?def\s+(self\.)?([A-Za-z_]\w*[?!=]?)/))
        bad = true if stack.empty?
        j = i
        unless st.match?(/\bend\s*\z/) && st.include?(";") || st.match?(/\)\s*=\s*\S/) || st.match?(/\Adef\s+[\w?!.]+\s*=\s*\S/)
          j += 1 while j < lines.size && !(lines[j].to_s.strip.match?(/\Aend\b/) && lines[j].to_s.length - lines[j].to_s.lstrip.length == ind)
        end
        part = [""].first(0)
        part << stack.join("\n") << lines[i..j].to_a.join("\n") << (m[1].to_s.empty? ? (vis.last || "public") : m[1].to_s) << (m[2].to_s + m[3].to_s)
        out << part
        i = j
      else
        skel << l << "\n"
      end
      i += 1
    end
    head = [""].first(0)
    head << (bad ? "" : skel)
    out.unshift(head)
    out
  end

  # Is the edit of this file one a method patch covers: the same shape,
  # no method removed?
  #: (String, String) -> bool
  def self.dev_patchable?(before, after)
    a = dev_code_parts(before)
    b = dev_code_parts(after)
    return false if a[0][0].to_s.empty? || b[0][0].to_s.empty? || a[0][0] != b[0][0]
    names = b[1..].to_a.map { |x| x[3].to_s }
    a[1..].to_a.all? { |x| names.include?(x[3].to_s) }
  end
  # tmp/rusp/dev_patch.rb: every method of the patched files, each in its
  # class or module, as the running app loads it.
  #: () -> void
  def self.dev_write_patch
    code = +"# Written by `rusp server`: the methods edited since the app last booted. Do not edit.\n"
    $rusp_cli_dev_patched.each do |f|
      parts = dev_code_parts(File.read(f))
      parts[1..].to_a.each do |x|
        nest = x[0].to_s.split("\n")
        code << nest.join("\n") << "\n" << x[1].to_s << "\n"
        code << "#{x[2]} :#{x[3]}\n" if x[2].to_s != "public" && !x[3].to_s.start_with?("self.")
        code << ("end\n" * nest.size)
      end
    end
    File.write(File.join(gen_dir, "dev_patch.rb.tmp"), code)
    File.rename(File.join(gen_dir, "dev_patch.rb.tmp"), File.join(gen_dir, "dev_patch.rb"))
  end

  #: (String) -> String
  def self.dev_state_path(name)
    File.join(Dir.pwd, DEV_STATE, name)
  end

  #: (String, String) -> void
  def self.dev_state_write(name, text)
    mkdir_p(DEV_STATE)
    File.write(dev_state_path(name), text)
  end

  #: (String) -> void
  def self.dev_state_clear(name)
    p = dev_state_path(name)
    File.delete(p) if File.exist?(p)
  end

  # The environment `rusp server` gives the app: the live-reload client on
  # (RUSP_LIVE_RELOAD=0 turns it off) and where a reload's boot check writes.
  #: () -> void
  def self.dev_loop_env
    ENV["RUSP_LIVE_RELOAD"] = "1" unless ENV["RUSP_LIVE_RELOAD"].to_s == "0"
    require "socket" # (dev_push, once: not on the first change)
    # The pages' socket idles with one heartbeat every 30 s instead of every 3,
    # unless a cable client that calls a socket stale after 6 s without one
    # listens (see dev_stale_clients?).
    ENV["RUSP_CABLE_PING_MS"] = "30000" if ENV["RUSP_CABLE_PING_MS"].to_s.empty? && !dev_stale_clients?
    mkdir_p(DEV_STATE)
    ENV["RUSP_DEV_CHECK_LOG"] = dev_state_path("boot.log")
    %w[build.txt boot.txt check.txt warnings.txt boot.log].each { |f| dev_state_clear(f) }
  end

  # Does the app have a cable client that wants the 3 s heartbeat (it calls
  # a socket stale after 6 s without one): turbo_stream_from in a view, or a
  # consumer of the stock cable client (createConsumer) in its scripts?
  #: () -> bool
  def self.dev_stale_clients?
    return true if app_glob("app/views/**/*.erb").any? { |f| File.read(f).include?("turbo_stream_from") }
    scripts = Dir.glob("{app/javascript,app/frontend,vendor/javascript}/**/*.{js,mjs,ts,jsx,tsx}") + Dir.glob("package.json")
    scripts.any? { |f| File.file?(f) && File.read(f).match?(/actioncable|createConsumer/) }
  end

  # `rusp build --sources`, its output shown as it was printed; on failure
  # kept in build.txt for the browser. True when it succeeded. In a fork of
  # this process where there is one (dev_in_fork: no Ruby to start, no CLI
  # to load). A success records what the sources were written from
  # (dev_sources_stamp), so the next `rusp server` starts on them as they are.
  #: (Array[String]) -> bool
  def self.dev_build_sources(cli)
    mkdir_p(DEV_STATE)
    log = dev_state_path("build.log")
    stamp = dev_sources_stamp # (before the build: a file saved during it gives another stamp)
    ok = dev_in_fork(cli, ["build", "--sources"], log) { build("app", true, false) }
    out = File.exist?(log) ? File.read(log) : ""
    print out
    $stdout.flush
    $rusp_cli_dev_views_failed = false
    if ok
      dev_state_clear("build.txt")
      dev_state_write("sources.log", out) # (said again when the next `rusp server` starts on these sources)
      File.write(DEV_SOURCES_STAMP, stamp)
    else
      dev_state_write("build.txt", out.empty? ? "rusp build --sources failed" : out)
    end
    ok
  end

  # The sources written again beside the running app (nothing restarts):
  # quiet unless it fails, when build.txt says why as after a save.
  #: (Array[String]) -> void
  def self.dev_refresh_sources(cli)
    log = dev_state_path("build.log")
    stamp = dev_sources_stamp
    if dev_in_fork(cli, ["build", "--sources"], log) { build("app", true, false) }
      dev_state_write("sources.log", File.exist?(log) ? File.read(log) : "")
      File.write(DEV_SOURCES_STAMP, stamp)
    else
      out = File.exist?(log) ? File.read(log) : ""
      print out
      dev_state_write("build.txt", out.empty? ? "rusp build --sources failed" : out)
    end
  end

  # What tmp/rusp/main.rb was last written from by `rusp server`; any other
  # build (rusp build, test, console, the db: tasks' sources...) deletes it
  # as it starts (build), as they write into tmp/rusp/ too.
  DEV_SOURCES_STAMP = "#{GEN_DIR}/dev_sources.stamp"

  # The inputs of `rusp build --sources` as a digest: the db: tasks' stamp
  # (the app's files, Rusp's cli/ and lib/, the RUSP_ and DATABASE_
  # settings) and the first-party gems and package.json the app's build
  # also reads.
  #: () -> String
  def self.dev_sources_stamp
    s = +"dev sources\n" + db_sources_stamp + "\n"
    (Dir.glob(File.join(RUSP_HOME, "gems/*/**/*.{rb,erb,css,js}")) + Dir.glob("package.json")).sort.each do |f|
      s << f << " " << File.mtime(f).to_f.to_s << "\n"
    end
    Rusp::Digest::SHA256.hexdigest(s).to_s
  end

  # Are the sources `rusp server` last wrote still those of the app as it
  # is? Then it starts on them: no build before the first request.
  #: () -> bool
  def self.dev_sources_fresh?
    return false unless File.exist?("#{gen_dir}/main.rb") && File.exist?(DEV_SOURCES_STAMP)
    File.read(DEV_SOURCES_STAMP) == dev_sources_stamp
  end

  # Runs the block (a build step of this CLI) in a fork of this process,
  # its output in `log`; true when it succeeded. Where there is no fork
  # (Windows) the CLI runs again with `args` instead.
  #: (Array[String], Array[String], String) { () -> void } -> bool
  def self.dev_in_fork(cli, args, log)
    unless Process.respond_to?(:fork) && !windows_host?
      pid = Process.spawn(*cli, *args, out: log, err: [:child, :out])
      _, st = Process.wait2(pid)
      return st.success?
    end
    pid = fork do
      code = 1
      begin
        $stdout.reopen(log, "w")
        $stderr.reopen($stdout)
        $rusp_nested = true # (as `rusp build` run by this command: it says nothing of its time)
        $rusp_cli_cmd = "build"
        $rusp_cli_build_memo = {} # (the app's files stay as they are while it builds: cli/rusp.rb app_glob)
        yield
        code = 0
      rescue SystemExit => e
        code = e.status
      rescue Exception => e # (anything: the child reports it and ends)
        $stderr.puts "#{e.class}: #{e.message}"
        $stderr.puts e.backtrace.to_a.first(8).join("\n") if $rusp_cli_verbose
      ensure
        $stdout.flush
        $stderr.flush
        exit!(code) # (none of this process's at_exit handlers: they are the server's)
      end
    end
    _, st = Process.wait2(pid)
    st.success?
  end

  # Does the app answer HTTP yet? Its socket accepts connections before a
  # worker serves them (the kernel queues them), so a connection is not
  # enough: one GET /rusp/dev/live (quiet: no request log line) waits on
  # the socket, checked without blocking, until its answer starts.
  $rusp_cli_ready_probe = nil
  #: (Integer) -> bool
  def self.dev_app_serves?(port)
    s = $rusp_cli_ready_probe
    if s.nil?
      host = ENV["HOST"].to_s
      host = "127.0.0.1" if host.empty? || host == "0.0.0.0"
      host = "::1" if host == "::"
      s = Socket.tcp(host, port, connect_timeout: 0.05)
      s.write("GET /rusp/dev/live HTTP/1.1\r\nHost: #{host.include?(":") ? "[#{host}]" : host}:#{port}\r\nAccept: application/json\r\nConnection: close\r\n\r\n")
      $rusp_cli_ready_probe = s
    end
    return false if IO.select([s], nil, nil, 0).nil?
    got = s.read_nonblock(64, exception: false)
    return false if got == :wait_readable
    dev_probe_close
    got.is_a?(String) && !got.empty? # (nil: closed unanswered, a process that stopped; the next call connects again)
  rescue SystemCallError, SocketError, IOError
    dev_probe_close
    false
  end

  #: () -> void
  def self.dev_probe_close
    s = $rusp_cli_ready_probe
    $rusp_cli_ready_probe = nil
    s.close unless s.nil? || s.closed?
  rescue IOError
    nil
  end

  # What changed between two dev_stamp values: "css" when only stylesheets
  # under app/assets were edited or added (the app serves them from disk in
  # development: nothing to rebuild, the page swaps them), "asset" when
  # only other files the pages load were (images, fonts: dev_static_asset?;
  # served from disk too, the page fetches them again), "js" when only
  # scripts under app/javascript were (served from disk too: the page
  # registers an edited Stimulus controller again), "view" when only
  # existing templates were (the views are written again and the running
  # app loads them: no restart), "code" when only method bodies were (see
  # dev_patchable?), else "full" (rebuild and reload the app).
  #: (String, String) -> String
  def self.dev_change_kind(before, after)
    a = before.split("\n")
    b = after.split("\n")
    changed = (a - b) + (b - a)
    return "full" if changed.empty?
    files_a = a.map { |l| l.split(" ")[0].to_s }
    files_b = b.map { |l| l.split(" ")[0].to_s }
    css = true
    js = true
    view = true
    code = true
    asset = true
    changed.each do |l|
      f = l.split(" ")[0].to_s
      return "full" unless files_b.include?(f) # a deleted (or renamed) file: the assets are built again
      new_file = !files_a.include?(f)
      asset = false unless dev_static_asset?(f)
      css = false unless f.start_with?("app/assets/") && f.end_with?(".css")
      next if new_file && (css || asset) # (a new stylesheet, image or font is served from disk as it is)
      return "full" if new_file
      js = false unless f.start_with?("app/javascript/") && (f.end_with?(".js") || f.end_with?(".mjs"))
      view = false unless dev_template?(f)
      if code
        old = $rusp_cli_dev_texts[f]
        code = !old.nil? && f.end_with?(".rb") && DEV_PATCHABLE.any? { |d| f.start_with?(d) } && dev_patchable?(old, File.read(f))
      end
    end
    return "css" if css
    return "asset" if asset
    return "js" if js
    return "view" if view
    return "code" if code
    "full"
  end

  # A file the pages load that the app serves from disk in development
  # (lib/rusp/server/dev_reload.rb: DevReload.file): images, fonts, icons,
  # media... under app/assets/ or public/; not stylesheets ("css") nor
  # scripts.
  #: (String) -> bool
  def self.dev_static_asset?(f)
    return false unless f.start_with?("app/assets/") || f.start_with?("public/")
    ext = File.extname(f).downcase
    !ext.empty? && ext != ".css" && ext != ".js" && ext != ".mjs"
  end

  # A stylesheet or template edit, answered without restarting the app;
  # true when done (also when the templates don't compile: the page shows
  # that error), false for a change that needs the whole reload.
  #: (String, String, String) -> bool
  def self.dev_fast_reload(cli, before, after)
    kind = dev_change_kind(before, after)
    return false if kind == "full" || ENV["RUSP_HOT_VIEWS"].to_s == "0"
    # After a whole reload that failed (the sources did not build, or the new
    # code did not boot) the running process predates it: only a whole
    # reload brings in every change since, and its boot check clears the
    # error. (A template error of the fast path leaves the running process
    # current: the next template edit takes the fast path again.)
    return false if File.exist?(dev_state_path("boot.txt"))
    return false if File.exist?(dev_state_path("build.txt")) && !$rusp_cli_dev_views_failed
    t0 = Time.now
    if kind == "view"
      mkdir_p(DEV_STATE)
      log = dev_state_path("build.log")
      ok = dev_compile_views(cli, log)
      out = File.exist?(log) ? File.read(log) : ""
      unless ok
        print out
        dev_state_write("build.txt", out.empty? ? "rusp build --views failed" : out)
        $rusp_cli_dev_views_failed = true
        status("failed", "the views don't compile: still serving the previous ones; fix the error above and save (the browser shows it too)")
        return true
      end
      dev_state_clear("build.txt")
      $rusp_cli_dev_views_failed = false
      dev_check_start
    elsif kind == "code"
      files = dev_changed_files(before, after)
      return false unless command_exists?("ruby") # (the syntax check)
      files.each do |f|
        pid = Process.spawn("ruby", "-c", f, out: File::NULL, err: File::NULL)
        _, st = Process.wait2(pid)
        return false unless st.success? # a syntax error: the whole reload reports it as before
      end
      files.each do |f|
        $rusp_cli_dev_patched << f unless $rusp_cli_dev_patched.include?(f)
        $rusp_cli_dev_texts[f] = File.read(f)
      end
      dev_write_patch
      dev_check_start
    end
    dev_check_start if kind == "css" || kind == "js" || kind == "asset" # (the checks cover scripts, stylesheets and what they load too)
    dev_note_change(kind, dev_changed_files(before, after))
    what = { "css" => "stylesheets (served from disk)", "js" => "scripts (served from disk)", "asset" => "assets (served from disk)", "view" => "views (no restart)", "code" => "methods (no restart)" }[kind].to_s
    status("reloaded", "#{what} in #{((Time.now - t0) * 1000).round} ms")
    true
  end

  # `rusp build --views` (the views, and the live views' templates), its
  # output in `log`; true when it succeeded. In a fork of this process where
  # there is one: no Ruby to start and no CLI to load, a few hundred
  # milliseconds less between a save and the page.
  #: (Array[String], String) -> bool
  def self.dev_compile_views(cli, log)
    dev_in_fork(cli, ["build", "--views"], log) do
      compile_views
      if File.exist?("#{gen_dir}/live.rb")
        compile_live(dashboard_compiled?("app", true))
        rusp_js_source if File.exist?("#{gen_dir}/rusp.js") # (colocated hooks edited: the rusp.js served from disk)
      end
    end
  end

  #: (String, String) -> Array[String]
  def self.dev_changed_files(before, after)
    a = before.split("\n")
    b = after.split("\n")
    out = [""].first(0)
    ((a - b) + (b - a)).each { |l| f = l.split(" ")[0].to_s; out << f unless out.include?(f) }
    out
  end

  # The change the page hears: its files first, then its number and kind.
  #: (String, Array[String]) -> void
  def self.dev_note_change(kind, files)
    $rusp_cli_dev_changes += 1
    dev_state_write("changed.txt", files.empty? ? "" : files.join("\n") + "\n")
    dev_state_write("change.txt", "#{$rusp_cli_dev_changes} #{kind}\n")
  end

  # ---- the push: the app told when the state above changed --------------------------

  DEV_PUSHED = %w[change.txt build.txt boot.txt check.txt].freeze
  $rusp_cli_dev_pushed = ""
  $rusp_cli_dev_push_thread = nil
  $rusp_cli_dev_push_again = false

  # The state files' sizes and times: another value whenever one changed.
  #: () -> String
  def self.dev_push_stamp
    s = +""
    DEV_PUSHED.each do |f|
      p = dev_state_path(f)
      s << f << ":" << File.size(p).to_s << ":" << File.mtime(p).to_f.to_s << ";" if File.exist?(p)
    end
    s
  end

  # From the watch loop: when the state changed, POST /rusp/dev/notify to
  # the app (in a thread: the loop never waits on it), which pushes the news
  # to the open pages. A change while a post is on its way posts again once
  # it is done.
  #: () -> void
  def self.dev_push_poll
    now = dev_push_stamp
    if now != $rusp_cli_dev_pushed
      $rusp_cli_dev_pushed = now
      $rusp_cli_dev_push_again = true
    end
    return unless $rusp_cli_dev_push_again
    t = $rusp_cli_dev_push_thread
    return if t && t.alive?
    $rusp_cli_dev_push_again = false
    $rusp_cli_dev_push_thread = Thread.new { dev_push }
  end

  # One POST /rusp/dev/notify to the app, over a plain socket: Net::HTTP
  # would stay in this process's memory for as long as `rusp server` runs.
  #: () -> void
  def self.dev_push
    host = ENV["HOST"].to_s
    host = "127.0.0.1" if host.empty? || host == "0.0.0.0"
    host = "::1" if host == "::"
    port = ENV["PORT"].to_s.empty? ? 3000 : ENV["PORT"].to_i
    Socket.tcp(host, port, connect_timeout: 1) do |s|
      s.write("POST /rusp/dev/notify HTTP/1.1\r\nHost: #{host.include?(":") ? "[#{host}]" : host}:#{port}\r\nAccept: */*\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
      begin
        s.readpartial(4096) while IO.select([s], nil, nil, 5) # (the answer, until the app closes)
      rescue EOFError
        nil
      end
    end
  rescue StandardError
    nil # (the app is not up: the pages catch up when they connect again)
  end

  # ---- the checks: undefined methods and constants, wrong arity... --------------

  # The command that runs the language server's checks on the app (errors
  # only): its binary when `rusp lsp` installed it for this version (the
  # release's download, or a clone's compile), else its sources on Ruby;
  # [] when neither is there.
  #: () -> Array[String]
  def self.dev_check_command
    return [""].first(0) if ENV["RUSP_DEV_CHECK"].to_s == "0"
    got = lsp_installed
    return [got, "--check", Dir.pwd, "--warnings", "--home", RUSP_HOME, "--cache", File.join(RUSP_CACHE_DIR, "lsp")] unless got.empty?
    dir = lsp_gem_dir
    return [""].first(0) if dir.empty?
    bin = File.join(RUSP_CACHE_DIR, "lsp", "rusp-lsp")
    stamp = bin + ".stamp"
    if File.exist?(bin) && File.exist?(stamp) && File.read(stamp) == lsp_stamp(dir)
      return [bin, "--check", Dir.pwd, "--warnings", "--home", RUSP_HOME, "--cache", File.join(RUSP_CACHE_DIR, "lsp")]
    end
    return [""].first(0) unless command_exists?("ruby")
    ["ruby", "-E", "UTF-8:UTF-8", "-r", File.join(RUSP_HOME, "cli/stubs"), "-e", "RUSP_LSP_INTERPRETED = true; load ARGV.shift", File.join(dir, "lsp.rb"),
     "--check", Dir.pwd, "--warnings", "--home", RUSP_HOME, "--cache", File.join(RUSP_CACHE_DIR, "lsp")]
  end

  # Starts the checks in the background (one at a time: a newer change
  # stops the one running).
  #: () -> void
  def self.dev_check_start
    stop_child($rusp_cli_dev_check_pid) if $rusp_cli_dev_check_pid > 0
    $rusp_cli_dev_check_pid = 0
    cmd = dev_check_command
    return if cmd.empty?
    mkdir_p(DEV_STATE)
    $rusp_cli_dev_check_pid = Process.spawn(*cmd, out: dev_state_path("check.out"), err: dev_state_path("check.err"))
  end

  # When the checks have finished: their errors in the terminal (file:line,
  # the message and the suggestion) and in check.txt for the browser.
  #: () -> void
  def self.dev_check_poll
    pid = $rusp_cli_dev_check_pid
    return if pid <= 0
    return if Process.wait(pid, Process::WNOHANG).nil?
    $rusp_cli_dev_check_pid = 0
    out = File.exist?(dev_state_path("check.out")) ? File.read(dev_state_path("check.out")) : ""
    found = [""].first(0) # errors: the terminal and the page
    warned = [""].first(0) # warnings (a missing view, a deprecated API): the terminal
    out.each_line do |l|
      m = l.chomp.match(/\A(.+?):(\d+):(\d+): (error|warning): (.*) \[([\w\/.-]+)\]\z/)
      next if m.nil?
      (m[4] == "error" ? found : warned) << "#{m[1]}:#{m[2]}:#{m[3]}: #{m[5]} [#{m[6]}]"
    end
    before = File.exist?(dev_state_path("check.txt")) ? File.read(dev_state_path("check.txt")) : ""
    before_w = File.exist?(dev_state_path("warnings.txt")) ? File.read(dev_state_path("warnings.txt")) : ""
    text = found.empty? ? "" : found.join("\n") + "\n"
    text_w = warned.empty? ? "" : warned.join("\n") + "\n"
    return if text == before && text_w == before_w
    found.empty? ? dev_state_clear("check.txt") : dev_state_write("check.txt", text)
    warned.empty? ? dev_state_clear("warnings.txt") : dev_state_write("warnings.txt", text_w)
    if found.empty? && warned.empty?
      status("check", "no problems left")
      return
    end
    found.each do |f|
      m = f.match(/\A(.+?):(\d+):\d+: (.*) \[[^\]]+\]\z/)
      status("error", m.nil? ? f : "#{m[1]}:#{m[2]}  #{m[3]}")
    end
    warned.each do |f|
      m = f.match(/\A(.+?):(\d+):\d+: (.*) \[[^\]]+\]\z/)
      status("warn", m.nil? ? f : "#{m[1]}:#{m[2]}  #{m[3]}")
    end
    n = found.size + warned.size
    status("check", "#{found.size} error#{found.size == 1 ? "" : "s"}, #{warned.size} warning#{warned.size == 1 ? "" : "s"}, found before any request reaches #{n == 1 ? "it" : "them"}#{found.empty? ? "" : " (every request gets the error page until #{found.size == 1 ? "it is" : "they are"} fixed)"}")
  end
end
