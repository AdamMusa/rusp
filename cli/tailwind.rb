# Tailwind CSS, as the tailwindcss-rails layout has it: the stylesheet's
# source is app/assets/tailwind/application.css (Tailwind 4) or
# app/assets/stylesheets/application.tailwind.css with
# config/tailwind.config.js (Tailwind 3), and the built file is
# app/assets/builds/tailwind.css, which `stylesheet_link_tag "tailwind"`
# names (/assets/tailwind.css, like every file under app/assets).
#
#   rusp build    -> runs the Tailwind CLI once when the stylesheet's source or
#                    the files it scans for class names changed (build/tailwind.stamp),
#                    then embeds the result with the other assets
#   rusp server   -> runs the CLI's watcher beside the app (its own process group,
#                    stopped with the app): a class added to a view is in the
#                    stylesheet the page reloads
#
# The CLI: TAILWINDCSS_INSTALL_DIR/tailwindcss (the variable tailwindcss-ruby
# reads), the app's node_modules/.bin/tailwindcss, the executable of an
# installed tailwindcss-ruby gem of the same major version, else
# `tailwindcss` on the PATH when its major version matches. Rusp never
# downloads it: without one, a tailwind.css already built is served as it
# is, and otherwise the build says how to install the CLI.
module RuspCLI
  TAILWIND_INPUTS = [["app/assets/tailwind/application.css", "4"], ["app/assets/stylesheets/application.tailwind.css", "3"]]
  TAILWIND_OUTPUT = "app/assets/builds/tailwind.css"
  TAILWIND_V3_CONFIG = "config/tailwind.config.js"
  # Where Tailwind finds class names (what tailwindcss-rails' templates scan)
  TAILWIND_SCANNED = ["app/views/**/*", "app/helpers/**/*", "app/javascript/**/*", "app/components/**/*", "app/assets/tailwind/**/*",
                      "app/assets/stylesheets/**/*.css", "config/tailwind.config.js"]

  $rusp_cli_tailwind_pid = 0

  # [source, major version] of the app's Tailwind stylesheet; ["", ""] when it has none.
  #: () -> Array[String]
  def self.tailwind_input
    TAILWIND_INPUTS.each { |i| return [i[0].to_s, i[1].to_s] if File.file?(i[0].to_s) }
    ["", ""]
  end

  # The major version of a Tailwind CLI ("" when it does not answer).
  #: (String) -> String
  def self.tailwind_cli_major(bin)
    out = begin
      IO.popen([bin, "--help"], err: [:child, :out], &:read).to_s
    rescue StandardError
      ""
    end
    out[/tailwindcss v(\d+)\./, 1].to_s
  end

  # The Tailwind CLI for this major version ("" when there is none).
  #: (String) -> String
  def self.tailwind_cli(major)
    dir = ENV["TAILWINDCSS_INSTALL_DIR"].to_s
    unless dir.empty?
      bin = File.join(dir, "tailwindcss")
      return File.expand_path(bin) if File.executable?(bin)
    end
    local = "node_modules/.bin/tailwindcss"
    return File.expand_path(local) if File.executable?(local)
    # an installed tailwindcss-ruby gem (its exe/<platform>/tailwindcss), newest first
    gems = [["", ""]].first(0)
    gems_rubygems_dirs.each do |gd|
      Dir.glob(File.join(gd, "gems", "tailwindcss-ruby-*")).each do |d|
        v = File.basename(d).delete_prefix("tailwindcss-ruby-")[/\A[\d.]+/].to_s
        next unless v.split(".").first == major
        Dir.glob(File.join(d, "exe", "*", "tailwindcss")).each { |b| gems << [v, b] if File.executable?(b) }
      end
    end
    best = gems.max_by { |g| g[0].to_s.split(".").map(&:to_i) }
    return best[1].to_s unless best.nil?
    return "tailwindcss" if command_exists?("tailwindcss") && tailwind_cli_major("tailwindcss") == major
    ""
  end

  # The CLI's arguments for a build (watch: the watcher's).
  #: (String, String, String, bool) -> Array[String]
  def self.tailwind_argv(bin, input, major, watch)
    argv = [bin, "-i", input, "-o", TAILWIND_OUTPUT]
    argv.concat(["-c", TAILWIND_V3_CONFIG]) if major == "3" && File.file?(TAILWIND_V3_CONFIG)
    if watch
      argv << (major == "3" ? "--watch" : "--watch=always") # (Tailwind 4 stops watching when its stdin closes)
    else
      argv << "--minify"
    end
    argv
  end

  # The files the stylesheet depends on, with their mtimes.
  #: (String) -> String
  def self.tailwind_stamp(bin)
    s = +"#{bin}\n"
    TAILWIND_SCANNED.each do |g|
      Dir.glob(g).sort.each { |f| s << f << " " << File.mtime(f).to_f.to_s << "\n" if File.file?(f) }
    end
    s
  end

  # `rusp build`: app/assets/builds/tailwind.css, built again when its
  # inputs changed. Under `rusp server` the watcher keeps it current.
  #: () -> void
  def self.compile_tailwind
    inp = tailwind_input
    input = inp[0].to_s
    major = inp[1].to_s
    return if input.empty? || ENV["RUSP_TAILWIND_WATCHING"].to_s == "1"
    bin = tailwind_cli(major)
    if bin.empty?
      how = major == "3" ? "`npm install -D tailwindcss@3` (node_modules/.bin/tailwindcss)" : "`gem install tailwindcss-ruby` (or set TAILWINDCSS_INSTALL_DIR)"
      if File.file?(TAILWIND_OUTPUT)
        status("tailwind", "no Tailwind #{major} CLI here: #{TAILWIND_OUTPUT} is served as it was built (#{how} to build it again)")
      else
        warn_msg("#{input}: no Tailwind #{major} CLI to build #{TAILWIND_OUTPUT}, so the app has no Tailwind stylesheet: #{how}")
      end
      return
    end
    stamp_file = "build/tailwind.stamp"
    stamp = tailwind_stamp(bin)
    return if File.file?(TAILWIND_OUTPUT) && File.file?(stamp_file) && File.read(stamp_file) == stamp
    mkdir_p(File.dirname(TAILWIND_OUTPUT))
    t0 = Time.now
    out = begin
      IO.popen(tailwind_argv(bin, input, major, false), err: [:child, :out], &:read).to_s
    rescue StandardError => e
      e.message
    end
    unless $?.success? && File.file?(TAILWIND_OUTPUT)
      die("#{input}: the Tailwind CLI failed:\n#{out.strip}")
    end
    mkdir_p("build")
    File.write(stamp_file, stamp)
    status("tailwind", "#{input} -> #{TAILWIND_OUTPUT} in #{(Time.now - t0).round(1)}s")
  end

  # `rusp server`: the CLI's watcher in its own process group (0 when the
  # app has no Tailwind stylesheet or no CLI).
  #: () -> Integer
  def self.tailwind_watch_start
    inp = tailwind_input
    return 0 if inp[0].to_s.empty?
    bin = tailwind_cli(inp[1].to_s)
    return 0 if bin.empty?
    compile_tailwind # (the first build before the app's, so the page has its stylesheet at once)
    ENV["RUSP_TAILWIND_WATCHING"] = "1" # the builds rusp server runs leave the file to the watcher
    Process.spawn(*tailwind_argv(bin, inp[0].to_s, inp[1].to_s, true), out: File::NULL, err: File::NULL, pgroup: true)
  end
end
