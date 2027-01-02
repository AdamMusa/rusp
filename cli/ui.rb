# How every rusp command prints: one module, so the style stays the same
# across commands.
#
#   status("create", "app/models/post.rb")   ->       create  app/models/post.rb
#   heading("Problems")                      -> a bold section title
#   check_item("ok", "spinel", "detail", "") -> ✓ spinel  detail
#   next_steps(["cd blog", "bin/dev"])       -> a small framed list
#   die("message\nhint")                     -> rusp: message (red), hint (dim), exit 1
#
# The status word is right-aligned in a 12-column field, then two spaces,
# then the path or message. Each word has its colour (UI_STATUS): green for
# what was written or run, blue for identical, yellow for skip / exist /
# force / warn, red for conflict / remove / failed.
#
# Colour only when the stream is a terminal, and never with NO_COLOR or
# RUSP_NO_COLOR set (to anything but ""): output that goes to a file, a pipe
# or a --json reader carries no escape codes. The marks and the frame (✓ ✗
# ╭─╮ ·) need a UTF-8 locale (LC_ALL, LC_CTYPE or LANG); under any other
# the output is ASCII ("ok  ", "FAIL", +--+), which every reader decodes.
module RuspCLI
  $rusp_ui_color = -1 # standard output: -1 not decided yet, 0 plain, 1 colour
  $rusp_ui_color_err = -1 # standard error, the same
  $rusp_ui_utf8 = -1 # the locale: -1 not decided yet, 0 ASCII, 1 UTF-8

  UI_CODES = { "bold" => "1", "dim" => "2", "red" => "31", "green" => "32", "yellow" => "33",
               "blue" => "34", "magenta" => "35", "cyan" => "36" }

  # Status word -> colour (a word not listed is green).
  UI_STATUS = { "create" => "green", "identical" => "blue", "exist" => "yellow", "skip" => "yellow",
                "force" => "yellow", "conflict" => "red", "remove" => "red", "invoke" => "", "route" => "green",
                "run" => "green", "append" => "green", "insert" => "green", "update" => "green",
                "note" => "cyan", "warn" => "yellow", "warning" => "yellow", "port" => "yellow",
                "failed" => "red", "fail" => "red", "error" => "red", "refused" => "red", "truncate" => "yellow",
                "stopping" => "yellow", "server" => "yellow", "change" => "cyan", "watching" => "cyan",
                "reloaded" => "green", "probing" => "cyan", "check" => "cyan", "stopped" => "red", "starting" => "cyan" }

  #: (bool) -> bool
  def self.ui_color?(err)
    v = err ? $rusp_ui_color_err : $rusp_ui_color
    if v < 0
      off = !ENV["NO_COLOR"].to_s.empty? || !ENV["RUSP_NO_COLOR"].to_s.empty? || ENV["TERM"].to_s == "dumb"
      tty = err ? $stderr.tty? : $stdout.tty?
      v = !off && tty ? 1 : 0
      if err
        $rusp_ui_color_err = v
      else
        $rusp_ui_color = v
      end
    end
    v == 1
  end

  #: () -> bool
  def self.ui_utf8?
    if $rusp_ui_utf8 < 0
      loc = ENV["LC_ALL"].to_s
      loc = ENV["LC_CTYPE"].to_s if loc.empty?
      loc = ENV["LANG"].to_s if loc.empty?
      loc = loc.downcase
      $rusp_ui_utf8 = loc.include?("utf-8") || loc.include?("utf8") ? 1 : 0
    end
    $rusp_ui_utf8 == 1
  end

  # utf in a UTF-8 locale, else ascii.
  #: (String, String) -> String
  def self.glyph(utf, ascii)
    ui_utf8? ? utf : ascii
  end

  # text in the styles named ("bold green", "dim", "red"), for standard
  # output; unchanged when it gets no colour.
  #: (String, String) -> String
  def self.paint(text, style)
    ui_paint(text, style, false)
  end

  # The same for standard error.
  #: (String, String) -> String
  def self.paint_err(text, style)
    ui_paint(text, style, true)
  end

  #: (String, String, bool) -> String
  def self.ui_paint(text, style, err)
    return text if style.empty? || text.empty? || !ui_color?(err)
    codes = style.split(" ").map { |s| UI_CODES[s].to_s }.reject(&:empty?)
    return text if codes.empty?
    "\e[#{codes.join(";")}m#{text}\e[0m"
  end

  # One status line: the word right-aligned in 12 columns, two spaces, the
  # text. A blank word continues the line above.
  #: (String, String) -> void
  def self.status(verb, text)
    color = UI_STATUS.key?(verb) ? UI_STATUS[verb].to_s : "green"
    word = verb.rjust(12)
    say(verb.empty? ? "#{word}  #{text}" : "#{paint(word, color.empty? ? "bold" : "bold " + color)}  #{text}")
  end

  # A section title (bold), e.g. "Problems".
  #: (String) -> void
  def self.heading(text)
    say paint(text, "bold")
  end

  #: (String) -> String
  def self.dim(text)
    paint(text, "dim")
  end

  # One row of a checklist: ✓ (ok), ✗ (fail), ! (warn) or - (skip), the
  # label in a column, its detail, and (when given) the fix on the next
  # line, dimmed.
  #: (String, String, String, String) -> void
  def self.check_item(state, label, detail, fix)
    mark = case state
           when "ok" then paint(glyph("✓", "ok  "), "green")
           when "fail" then paint(glyph("✗", "FAIL"), "red")
           when "warn" then paint(glyph("!", "warn"), "yellow")
           else paint(glyph("-", "skip"), "dim")
           end
    text = detail.empty? ? label : "#{label.ljust(10)} #{detail}"
    say "  #{mark} #{text}"
    say "#{glyph("    ", "       ")}#{dim(fix)}" unless fix.empty?
  end

  # The mark before a closing line: ✓ / ✗ (nothing in an ASCII locale).
  #: (bool) -> String
  def self.result_mark(ok)
    return "" unless ui_utf8?
    ok ? paint("✓", "green") + " " : paint("✗", "red") + " "
  end

  # A framed list of what to do next (commands, one per line).
  #: (String, Array[String]) -> void
  def self.next_steps(title, lines)
    w = title.length + 2
    lines.each { |l| w = l.length if l.length > w }
    h = glyph("─", "-")
    v = glyph("│", "|")
    say ""
    say "  " + dim(glyph("╭", "+") + h + " ") + paint(title, "bold") + " " + dim(h * (w - title.length) + glyph("╮", "+"))
    lines.each { |l| say "  " + dim(v) + "  " + paint(l, l.start_with?("#") ? "dim" : "") + " " * (w - l.length + 1) + dim(v) }
    say "  " + dim(glyph("╰", "+") + h * (w + 3) + glyph("╯", "+"))
  end

  # The end of `rusp new`: what was made, then what to run next (not when
  # another command, `rusp convert`, starts from a new app: it says its own).
  $rusp_new_summary_quiet = false

  #: (String, String, Array[String]) -> void
  def self.new_summary(name, mode, steps)
    toolchain_new_app # SQLite's libraries, the first time (cli/toolchain.rb)
    return if $rusp_new_summary_quiet
    gem = $rusp_cli_new_missing_gem.to_s
    steps = steps.first(1) + ["bundle install   # #{gem}, the database adapter (or rusp check --fix)"] + steps.drop(1) unless gem.empty?
    lock = File.exist?("rusp.lock") ? File.read("rusp.lock")[/^spinel (\S+)/, 1].to_s : ""
    say ""
    say "  #{result_mark(true)}Created #{paint(name, "bold")}, a Rusp #{RUSP_VERSION} #{mode}app" +
        (lock.empty? ? "" : dim(" (Spinel #{lock[0, 12]}, pinned in rusp.lock)"))
    next_steps("Next steps", steps)
  end

  # The last line of a release build: the binary, its size, the time.
  #: (String, Float) -> void
  def self.build_summary(out, t0)
    say ""
    dot = dim(glyph("·", "-"))
    say "#{result_mark(true)}Built #{paint(rel_path(out), "bold")} #{dot} #{human_size(File.size(out))} #{dot} #{elapsed(t0)}"
  end

  # `rusp server`'s first lines; the app prints the address once it listens.
  #: () -> void
  def self.server_banner
    env = ENV["RUSP_ENV"].to_s.empty? ? "development" : ENV["RUSP_ENV"].to_s
    say "=> Booting Rusp"
    say "=> Rusp #{RUSP_VERSION} application starting in #{env}"
    say "=> Run `rusp server --help` for more startup options"
  end

  # Routes as the app prints them: Prefix (right-aligned), Verb, URI
  # Pattern, Controller#Action, under a header.
  #: (Array[Array[String]]) -> void
  def self.route_sheet(rows)
    all = [["Prefix", "Verb", "URI Pattern", "Controller#Action"]] + rows
    w0 = all.map { |r| r[0].to_s.length }.max.to_i
    w1 = all.map { |r| r[1].to_s.length }.max.to_i
    w2 = all.map { |r| r[2].to_s.length }.max.to_i
    all.each { |r| say "#{r[0].to_s.rjust(w0)} #{r[1].to_s.ljust(w1)} #{r[2].to_s.ljust(w2)} #{r[3]}" }
  end

  # A titled group of `rusp --help`: each command and what it does, aligned.
  #: (String, Array[Array[String]]) -> void
  def self.usage_section(title, rows)
    say ""
    heading title
    say "" if title.end_with?("are:")
    rows.each do |r|
      d = r[1].to_s
      say "  #{paint(r[0].to_s.ljust(41), "bold")} #{d[0, 1].to_s.upcase}#{d[1..]}"
    end
  end

  # Seconds since t0, as "0.4s" or "1m 12s".
  #: (Float) -> String
  def self.elapsed(t0)
    s = Time.now.to_f - t0
    return "#{s.round(1)}s" if s < 60
    "#{(s / 60).floor}m #{(s % 60).round}s"
  end

  # A duration: "412ms" under a second, "1.8s", "2m 14s".
  #: (Float) -> String
  def self.duration_text(s)
    return "#{(s * 1000).round}ms" if s < 1
    return "#{s.round(1)}s" if s < 60
    "#{(s / 60).floor}m #{(s % 60).round}s"
  end

  # Seconds since this command started (the launcher's first line, or this
  # file's when no launcher ran it).
  #: () -> Float
  def self.since_start
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - $rusp_t0
  end

  # Every command's last line, on standard error (piped and --json output
  # stay as they are): "done in 1.8s", or "failed after 3.2s". A command
  # this one runs (rusp server rebuilding, rusp check's build) says nothing:
  # RUSP_NESTED. `rusp server` and `rusp console` say "ready in" instead.
  #: (bool) -> void
  def self.say_time(ok)
    return if $rusp_time_said || $rusp_nested
    $rusp_time_said = true
    t = duration_text(since_start)
    $stderr.puts(ok ? paint_err("done in #{t}", "dim") : paint_err("failed after #{t}", "red"))
  end

  # "ready in 412ms": a long-running command, once it serves.
  #: () -> void
  def self.say_ready
    return if $rusp_nested
    $rusp_time_said = true
    $stderr.puts paint_err("ready in #{duration_text(since_start)}", "dim")
  end
  $rusp_time_said = false

  # A step that takes a while and prints nothing itself: on a terminal a
  # spinner with the step and its elapsed time, "⠹ Checking the build
  # steps  3.2s", cleared when it ends (the caller then prints its result
  # line); elsewhere (a pipe, a log, --json) nothing. Answers the block's value.
  def self.with_spinner(label)
    return yield unless $stdout.tty? && !$rusp_spinner_off
    frames = ui_utf8? ? %w[⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏] : ["|", "/", "-", "\\"]
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    stop = false
    th = Thread.new do
      i = 0
      until stop
        t = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
        $rusp_out_lock.synchronize do
          $stdout.print "\r\e[2K  #{paint(frames[i % frames.size], "cyan")} #{label}  #{dim(duration_text(t))}"
          $stdout.flush
        end
        i += 1
        sleep 0.1
      end
    end
    $rusp_spinner_on = true
    begin
      yield
    ensure
      $rusp_spinner_on = false
      stop = true
      th.join
      $stdout.print "\r\e[2K"
      $stdout.flush
    end
  end
  $rusp_spinner_off = false
  $rusp_say_mute = false # rusp convert: say prints nothing while a step runs (cli/convert.rb, convert_step)
  $rusp_spinner_on = false
  $rusp_out_lock = Mutex.new # (the spinner's redraws and the command's own lines, one at a time)

  # A path as the user sees it: relative to here when it is below here.
  #: (String) -> String
  def self.rel_path(path)
    root = Dir.pwd + "/"
    path.start_with?(root) ? path.delete_prefix(root) : path
  end

  # "1 migration", "3 migrations".
  #: (Integer, String) -> String
  def self.count_noun(n, word)
    "#{n} #{n == 1 ? word : word + "s"}"
  end

  # A size in bytes as "4.6 MB" / "812 KB".
  #: (Integer) -> String
  def self.human_size(bytes)
    return "#{(bytes / 1024.0 / 1024.0).round(1)} MB" if bytes >= 1024 * 1024
    "#{(bytes / 1024.0).round} KB"
  end

  # A warning on standard error: "rusp: warning: ..." (yellow).
  #: (String) -> void
  def self.warn_msg(msg)
    $stderr.puts paint_err("rusp: warning:", "bold yellow") + " " + msg
  end

  # An error on standard error: the first line red, each further line (the
  # usage, a hint) dimmed under it.
  #: (String) -> void
  def self.error_msg(msg)
    lines = msg.split("\n")
    first = lines.empty? ? "" : lines[0].to_s
    $stderr.puts paint_err("rusp:", "bold red") + " " + paint_err(first, "red")
    lines.drop(1).each { |l| $stderr.puts(l.empty? ? "" : paint_err(l, "dim")) }
  end

  # ---- the compile: Spinel's phases as stages ---------------------------------------

  $rusp_build_verbose = false # rusp build --verbose: Spinel's own output as it comes
  $rusp_stage_label = ""
  $rusp_stage_t0 = 0.0

  BUILD_LOG = "log/build.log"

  # A stage of the compile begins: on a terminal "… Analyzing app (Spinel)",
  # replaced by its closing line (stage_done).
  #: (String) -> void
  def self.stage_begin(label)
    $rusp_stage_label = label
    $rusp_stage_t0 = Time.now.to_f
    return unless $stdout.tty? && !$rusp_build_verbose
    $stdout.print "#{" " * 14}#{paint(glyph("…", "..."), "cyan")} #{label}"
    $stdout.flush
  end

  # The stage under way is done (ok) or failed: "✓ Compiling C (4 units)  41.0s".
  #: (bool, String) -> void
  def self.stage_done(ok, label)
    return if $rusp_stage_label.empty?
    $stdout.print "\r\e[2K" if $stdout.tty? && !$rusp_build_verbose
    mark = ok ? paint(glyph("✓", "ok  "), "green") : paint(glyph("✗", "FAIL"), "red")
    text = label.empty? ? $rusp_stage_label : label
    say "#{" " * 14}#{mark} #{text.ljust(28)} #{dim(elapsed($rusp_stage_t0))}" unless $rusp_build_verbose
    $rusp_stage_label = ""
  end

  # Runs Spinel (argv) with its phase timings on, showing each phase as a
  # stage; everything Spinel and the C compiler print goes to log/build.log
  # (with --verbose, to the terminal as well). Answers that output.
  #: (Array[String]) -> String
  def self.compile_in_stages(argv)
    mkdir_p("log")
    args = argv.dup
    args << "--timing" unless args.include?("--timing")
    buf = +""
    stage_begin("Analyzing app (Spinel)")
    IO.popen(args, err: [:child, :out]) do |io|
      io.each_line do |l|
        buf << l
        if $rusp_build_verbose
          $stdout.print(l)
          $stdout.flush
        end
        m = l.match(/\Aspinel-timing: phase=(analysis|write_c|cc_compile|cc_link|cc_total)\b/)
        next if m.nil?
        case m[1].to_s
        when "analysis"
          stage_done(true, "")
          stage_begin("Generating C")
        when "write_c"
          stage_done(true, "")
          stage_begin("Compiling C")
        when "cc_compile"
          n = l[/units=(\d+)/, 1].to_s # (an incremental build's units; a release build's parts)
          n = l[/parts=(\d+)/, 1].to_s if n.empty?
          stage_done(true, n.empty? ? "" : "Compiling C (#{count_noun(n.to_i, "unit")})")
          stage_begin("Linking")
        when "cc_link"
          stage_done(true, "")
        when "cc_total"
          stage_done(true, $rusp_stage_label == "Compiling C" ? "Compiling and linking C" : "")
        end
      end
    end
    File.write(BUILD_LOG, buf)
    buf
  end

  # After the compile: Spinel's warnings about the app's own files (not
  # Rusp's, not the build's generated sources), one line each, grouped by
  # file; --verbose showed them raw already.
  #: (String) -> void
  def self.app_warnings(out)
    return if $rusp_build_verbose
    rows = [""].first(0)
    out.each_line do |raw|
      m = raw.chomp.match(/\Aspinel: ([^:\s][^:]*\.rb):(\d+)(?::\d+)?: warning: (.*)\z/)
      next if m.nil?
      file = refusal_file(m[1].to_s) # (cli/check.rb: build/ copies -> app/, Rusp's lib -> rusp/lib/)
      next if file.start_with?("rusp/lib/") || file.start_with?("/") || file.start_with?("build/")
      rows << "#{file}:#{m[2]}: #{m[3].to_s.sub(/\Ainline RBS: /, "type comment: ")}"
    end
    return if rows.empty?
    rows.uniq.sort.each { |r| status("warning", r) }
  end

  # A compile that wrote no binary and named no refusal: the last lines
  # that say something (no timings, no warnings), and where the rest is.
  #: (String) -> void
  def self.compile_failure_tail(out)
    lines = out.lines.map(&:chomp).reject { |l| l.empty? || l.start_with?("spinel-timing:") || l.include?(": warning: ") }
    say ""
    lines.last(12).each { |l| say "  #{dim(l)}" }
    say "  full log: #{BUILD_LOG}"
  end
end
