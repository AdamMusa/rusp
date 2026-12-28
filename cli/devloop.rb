# `rusp server`'s development loop around the app it runs on Fluxpinel:
# what the browser and the terminal are told after each change.
#
#   tmp/rusp_dev/build.txt   `rusp build --sources` failed: its output (the
#                            previous version keeps serving)
#   tmp/rusp_dev/boot.txt    the new code did not boot on a reload (written by
#                            the app: lib/rusp/server/dev_loop.rb)
#   tmp/rusp_dev/check.txt   what the language server's checks find (Blog.ne:
#                            did you mean 'new'?), one per line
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
    %w[build.txt boot.txt check.txt boot.log].each { |f| dev_state_clear(f) }
  end

  # `rusp build --sources`, its output shown as it was printed; on failure
  # kept in build.txt for the browser. True when it succeeded.
  #: (String) -> bool
  def self.dev_build_sources(cli)
    mkdir_p(DEV_STATE)
    log = dev_state_path("build.log")
    pid = Process.spawn(cli, "build", "--sources", out: log, err: [:child, :out])
    _, st = Process.wait2(pid)
    ok = st.success?
    out = File.exist?(log) ? File.read(log) : ""
    print out
    $stdout.flush
    if ok
      dev_state_clear("build.txt")
    else
      dev_state_write("build.txt", out.empty? ? "rusp build --sources failed" : out)
    end
    ok
  end

  # What changed between two dev_stamp values: "css" when only stylesheets
  # did (the page swaps them), else "full".
  #: (String, String) -> String
  def self.dev_change_kind(before, after)
    a = before.split("\n")
    b = after.split("\n")
    changed = (a - b) + (b - a)
    return "full" if changed.empty?
    changed.each do |l|
      f = l.split(" ")[0].to_s
      return "full" unless f.end_with?(".css") || f.end_with?(".scss")
    end
    "css"
  end

  #: (String) -> void
  def self.dev_note_change(kind)
    $rusp_cli_dev_changes += 1
    dev_state_write("change.txt", "#{$rusp_cli_dev_changes} #{kind}\n")
  end

  # ---- the checks: undefined methods and constants, wrong arity... --------------

  # The command that runs the language server's checks on the app (errors
  # only): its compiled binary when `rusp lsp` built it for this version,
  # else its sources on Ruby; [] when neither is there.
  #: () -> Array[String]
  def self.dev_check_command
    dir = lsp_gem_dir
    return [""].first(0) if dir.empty? || ENV["RUSP_DEV_CHECK"].to_s == "0"
    bin = File.join(RUSP_CACHE_DIR, "lsp", "rusp-lsp")
    stamp = bin + ".stamp"
    if File.exist?(bin) && File.exist?(stamp) && File.read(stamp) == lsp_stamp(dir)
      return [bin, "--check", Dir.pwd, "--errors", "--home", RUSP_HOME]
    end
    return [""].first(0) unless command_exists?("ruby")
    ["ruby", "-E", "UTF-8:UTF-8", "-e", "RUSP_LSP_INTERPRETED = true; load ARGV.shift", File.join(dir, "lsp.rb"),
     "--check", Dir.pwd, "--errors", "--home", RUSP_HOME]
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
    found = [""].first(0)
    out.each_line do |l|
      m = l.chomp.match(/\A(.+?):(\d+):(\d+): error: (.*) \[([\w\/.-]+)\]\z/)
      found << "#{m[1]}:#{m[2]}:#{m[3]}: #{m[4]} [#{m[5]}]" unless m.nil?
    end
    before = File.exist?(dev_state_path("check.txt")) ? File.read(dev_state_path("check.txt")) : ""
    text = found.empty? ? "" : found.join("\n") + "\n"
    return if text == before
    if found.empty?
      dev_state_clear("check.txt")
      status("check", "no problems left") unless before.empty?
      return
    end
    dev_state_write("check.txt", text)
    found.each do |f|
      m = f.match(/\A(.+?):(\d+):\d+: (.*) \[[^\]]+\]\z/)
      status("error", m.nil? ? f : "#{m[1]}:#{m[2]}  #{m[3]}")
    end
    status("check", "#{found.size} problem#{found.size == 1 ? "" : "s"} found before any request reaches #{found.size == 1 ? "it" : "them"} (the page shows #{found.size == 1 ? "it" : "them"} too)")
  end
end
