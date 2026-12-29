# `rusp server`'s development loop around the app it runs on Fluxpinel:
# what the browser and the terminal are told after each change.
#
#   tmp/rusp_dev/build.txt   `rusp build --sources` failed: its output (the
#                            previous version keeps serving)
#   tmp/rusp_dev/boot.txt    the new code did not boot on a reload (written by
#                            the app: lib/rusp/server/dev_loop.rb)
#   tmp/rusp_dev/check.txt   the errors the language server's checks find
#                            (Blog.ne: did you mean 'new'?), one per line;
#                            warnings.txt their warnings (the terminal only)
#   tmp/rusp_dev/change.txt  "<n> css" or "<n> full": the last change, so a
#                            stylesheet-only edit swaps stylesheets in the page
#
# The app (development builds only) reads these: pages get the live-reload
# client, an HTML request while build.txt or boot.txt exists gets the
# development error page, and /rusp/dev/live answers the client.
module RuspCLI
  DEV_STATE = "tmp/rusp_dev"
  $rusp_cli_dev_check_pid = 0
  $rusp_cli_dev_changes = 0
  $rusp_cli_dev_texts = { "" => "" } # the app's Ruby files as the running app loaded them
  $rusp_cli_dev_texts.delete("")
  $rusp_cli_dev_patched = [""].first(0) # files whose methods build/dev_patch.rb redefines
  $rusp_cli_dev_views_failed = false # build.txt holds the views' error (`rusp build --views`), not the sources'

  # Folders whose classes a method edit can patch in place.
  DEV_PATCHABLE = %w[app/controllers/ app/helpers/ app/models/ app/jobs/ app/mailers/ app/channels/ app/components/].freeze

  # Remembers the app's Ruby as the app now runs it (after a full build).
  #: () -> void
  def self.dev_snapshot
    $rusp_cli_dev_texts.clear
    $rusp_cli_dev_patched.clear
    Dir.glob("app/**/*.rb").each { |f| $rusp_cli_dev_texts[f] = File.read(f) }
    p = File.join("build", "dev_patch.rb")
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

  # build/dev_patch.rb: every method of the patched files, each in its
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
    File.write(File.join("build", "dev_patch.rb.tmp"), code)
    File.rename(File.join("build", "dev_patch.rb.tmp"), File.join("build", "dev_patch.rb"))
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
    mkdir_p(DEV_STATE)
    ENV["RUSP_DEV_CHECK_LOG"] = dev_state_path("boot.log")
    %w[build.txt boot.txt check.txt warnings.txt boot.log].each { |f| dev_state_clear(f) }
  end

  # `rusp build --sources`, its output shown as it was printed; on failure
  # kept in build.txt for the browser. True when it succeeded.
  #: (String) -> bool
  def self.dev_build_sources(cli)
    mkdir_p(DEV_STATE)
    log = dev_state_path("build.log")
    pid = Process.spawn(*cli, "build", "--sources", out: log, err: [:child, :out])
    _, st = Process.wait2(pid)
    ok = st.success?
    out = File.exist?(log) ? File.read(log) : ""
    print out
    $stdout.flush
    $rusp_cli_dev_views_failed = false
    if ok
      dev_state_clear("build.txt")
    else
      dev_state_write("build.txt", out.empty? ? "rusp build --sources failed" : out)
    end
    ok
  end

  # What changed between two dev_stamp values: "css" when only stylesheets
  # under app/assets were edited (the app serves them from disk in
  # development: nothing to rebuild, the page swaps them), "view" when only
  # existing templates were (the views are written again and the running
  # app loads them: no restart), else "full" (rebuild and reload the app).
  #: (String, String) -> String
  def self.dev_change_kind(before, after)
    a = before.split("\n")
    b = after.split("\n")
    changed = (a - b) + (b - a)
    return "full" if changed.empty?
    files_a = a.map { |l| l.split(" ")[0].to_s }
    files_b = b.map { |l| l.split(" ")[0].to_s }
    css = true
    view = true
    code = true
    changed.each do |l|
      f = l.split(" ")[0].to_s
      return "full" unless files_a.include?(f) && files_b.include?(f) # a new or deleted file
      css = false unless f.start_with?("app/assets/") && f.end_with?(".css")
      view = false unless f.start_with?("app/views/") && f.end_with?(".erb")
      if code
        old = $rusp_cli_dev_texts[f]
        code = !old.nil? && f.end_with?(".rb") && DEV_PATCHABLE.any? { |d| f.start_with?(d) } && dev_patchable?(old, File.read(f))
      end
    end
    return "css" if css
    return "view" if view
    return "code" if code
    "full"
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
      pid = Process.spawn(*cli, "build", "--views", out: log, err: [:child, :out])
      _, st = Process.wait2(pid)
      out = File.exist?(log) ? File.read(log) : ""
      unless st.success?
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
    dev_note_change(kind)
    what = { "css" => "stylesheets (served from disk)", "view" => "views (no restart)", "code" => "methods (no restart)" }[kind].to_s
    status("reloaded", "#{what} in #{((Time.now - t0) * 1000).round} ms")
    true
  end

  #: (String, String) -> Array[String]
  def self.dev_changed_files(before, after)
    a = before.split("\n")
    b = after.split("\n")
    out = [""].first(0)
    ((a - b) + (b - a)).each { |l| f = l.split(" ")[0].to_s; out << f unless out.include?(f) }
    out
  end

  #: (String) -> void
  def self.dev_note_change(kind)
    $rusp_cli_dev_changes += 1
    dev_state_write("change.txt", "#{$rusp_cli_dev_changes} #{kind}\n")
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
    status("check", "#{found.size} error#{found.size == 1 ? "" : "s"}, #{warned.size} warning#{warned.size == 1 ? "" : "s"}, found before any request reaches #{n == 1 ? "it" : "them"}#{found.empty? ? "" : " (the page shows the errors too)"}")
  end
end
