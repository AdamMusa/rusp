# `rusp lsp`: the Rusp language server (the rusp_lsp development gem).
# The rusp command compiles this file with Spinel once per version into
# its cache and runs it; editors start it with `rusp lsp` and talk LSP over
# stdin/stdout.
#
#   rusp-lsp [--cli RUSP] [--spinel SPINEL] [--home RUSP_HOME] [--version V] [--cache DIR]
#   rusp-lsp --check DIR [--time] [--errors | --warnings]
#                                   every file's diagnostics, as rusp lsp
#                                   sends them, one per line; exit 1 on errors
#                                   (--errors: the errors only; --warnings: errors
#                                   and warnings, as `rusp server` shows them at
#                                   boot and on each reload)
# --cache DIR: where the server keeps what it read of Rusp's own sources
# (rusp-api.txt), so the next start reads that instead.
# (Rusp's lib/ is on the require path: `spinel lsp.rb -I <rusp>/lib`.)
unless defined?(RUSP_LSP_INTERPRETED)
  require "rusp/server/native"
  require "rusp/support/json"
  require_relative "../../cli/stubs" # what the quick fixes create: what `rusp generate` writes
end
require_relative "lsp/text"
require_relative "lsp/outline"
require_relative "lsp/routes"
require_relative "lsp/schema"
require_relative "lsp/locales"
require_relative "lsp/index"
require_relative "lsp/spans"
require_relative "lsp/checks"
require_relative "lsp/calls"
require_relative "lsp/complete"
require_relative "lsp/navigate"
require_relative "lsp/analysis"
require_relative "lsp/features"
require_relative "lsp/server"

module RuspLsp
  VERSION_BOX = [""]

  #: () -> String
  def self.version
    VERSION_BOX[0]
  end

  # `--check DIR`: the pure checks over every file of the app at DIR.
  #: (String, String, bool, Integer, String) -> Integer
  def self.check_command(dir, home, time, worst, cache)
    root = Server.app_root(File.expand_path(dir))
    if root.empty?
      STDERR.puts "rusp lsp --check: no Rusp app at #{dir} (no config/routes.rb or app.rb)"
      return 2
    end
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    c0 = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
    index = AppIndex.new(root, home)
    index.rusp_cache = cache
    index.load_all
    t1 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    c1 = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
    files = index.ruby_files + index.view_files
    files << index.routes_file unless files.include?(index.routes_file)
    errors = 0
    count = 0
    slowest = 0.0
    slowest_wall = 0.0
    slow_file = ""
    files.each do |f|
      text = index.text(f)
      s = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      c = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
      list = Checks.run(index, f, text)
      e = (Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - c) * 1000.0
      w = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - s) * 1000.0
      slowest_wall = w if w > slowest_wall
      if e > slowest
        slowest = e
        slow_file = f
      end
      list.each do |d|
        next if d.severity > worst
        count += 1
        errors += 1 if d.severity == Diag::ERROR
        sev = d.severity == Diag::ERROR ? "error" : (d.severity == Diag::WARNING ? "warning" : (d.severity == Diag::INFO ? "info" : "hint"))
        puts "#{f}:#{d.line + 1}:#{d.col + 1}: #{sev}: #{d.message} [#{d.code}]"
      end
    end
    t2 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    if time
      puts "index: #{((c1 - c0) * 1000).round(1)}ms cpu, #{((t1 - t0) * 1000).round(1)}ms wall (#{index.models.size} models, #{index.controllers.size} controllers, " \
           "#{index.routes.size} routes, #{index.views.size + index.partials.size + index.layouts.size} templates); " \
           "checks: #{files.size} files in #{((t2 - t1) * 1000).round(1)}ms wall, slowest #{slowest.round(1)}ms cpu (#{slow_file}; " \
           "slowest wall #{slowest_wall.round(1)}ms)"
    end
    puts "#{count} diagnostic#{count == 1 ? "" : "s"} (#{errors} error#{errors == 1 ? "" : "s"})"
    errors > 0 ? 1 : 0
  end

  #: (Array[String]) -> void
  def self.main(argv)
    cli = "rusp"
    spinel = "spinel"
    home = File.expand_path("../..", __dir__)
    check = ""
    cache = ""
    time = false
    worst = Diag::HINT
    i = 0
    while i < argv.length
      a = argv[i].to_s
      case a
      when "--cli" then cli = argv[i += 1].to_s
      when "--spinel" then spinel = argv[i += 1].to_s
      when "--home" then home = argv[i += 1].to_s
      when "--version" then VERSION_BOX[0] = argv[i += 1].to_s
      when "--check" then check = argv[i += 1].to_s
      when "--cache" then cache = argv[i += 1].to_s
      when "--time" then time = true
      when "--errors" then worst = Diag::ERROR
      when "--warnings" then worst = Diag::WARNING
      end
      i += 1
    end
    exit(check_command(check, home, time, worst, cache)) unless check.empty?
    STDOUT.sync = true
    Server.new(cli, spinel, home, cache).run
  end
end

RuspLsp.main(ARGV)
